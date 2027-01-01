"""维护者手动执行 python tool/prepare_sr_weights.py 生成超分权重和许可。

传入 --source-dir 目录可离线生成。目录内按原名平放 4 个 GLSL、ACNet.p
和 LICENSE-MIT，保留原始换行。应用构建和运行均无需执行此脚本。
"""

import argparse
import hashlib
from pathlib import Path
import re
from urllib.request import urlopen


OUTPUT = Path(__file__).resolve().parents[1] / "native" / "super_resolution"
ANIME4K = "bloc97/Anime4K/7684e9586f8dcc738af08a1cdceb024cc184f426"
ACNET = "TianZerL/Anime4KCPP/50c5d1b99965d804eeecfab9b48acfcaffddee3d"
SHADERS = {
    "anime4k_s": (
        "glsl/Upscale/Anime4K_Upscale_CNN_x2_S.glsl",
        "4c53ec2e287908f7ee7bcb266b0170421626d663576468b7d7dafc62962649a4",
    ),
    "anime4k_s_denoise": (
        "glsl/Upscale+Denoise/Anime4K_Upscale_Denoise_CNN_x2_S.glsl",
        "1a45ad3aa20d8368399f2fd46791deed957c2fd0a4afd131cc92516827abab93",
    ),
    "anime4k_l": (
        "glsl/Upscale/Anime4K_Upscale_CNN_x2_L.glsl",
        "db1fedf7be82f6fd9034e6bf39b64daf2b7576988bb584ec38f24f5236b1cd97",
    ),
    "anime4k_l_denoise": (
        "glsl/Upscale+Denoise/Anime4K_Upscale_Denoise_CNN_x2_L.glsl",
        "6cc4604c9544fd4fd9e3a75fd797511bf5fe1e626e9e1dbcee03302823a63207",
    ),
}


def read_source(directory, repo, path, digest):
    if directory is None:
        with urlopen(f"https://raw.githubusercontent.com/{repo}/{path}", timeout=30) as response:
            data = response.read(2 << 20)
    else:
        data = (directory / Path(path).name).read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"{path} 的 SHA-256 与固定版本不符")
    return data.decode("utf-8")


def numbers(text):
    # 保留上游十进制精度，让 C 编译器直接舍入至 float32。
    for item in text.strip().rstrip(",").split(","):
        value = item.strip().lstrip("+").rstrip("f")
        if re.fullmatch(r"-?\d+", value):
            value += ".0"
        yield value + "f"


def anime4k(shader, large):
    passes = iter(shader.split("//!DESC")[1:-1])  # 末尾的像素重排没有参数
    inputs = 3
    for outputs in ((8, 8, 8, 12) if large else (4, 4, 4, 4)):
        matrices = {}
        biases = []
        # 每个 pass 产生四个输出通道，go_N 依次取正特征、负特征的四通道组。
        for _ in range(outputs // 4):
            code = next(passes)
            for values, group, x, y in re.findall(
                r"mat4\(([^)]+)\) \* go_(\d+)\((-?\d)\.0, (-?\d)\.0\)", code
            ):
                # GLSL 矩阵按列存储，一列是一个输入通道对四个输出的贡献。
                weights = list(numbers(values))
                for col in range(4):
                    key = (int(y), int(x), 4 * int(group) + col)
                    matrices.setdefault(key, []).extend(weights[4 * col:4 * col + 4])
            biases.extend(numbers(re.search(r"result \+= vec4\(([^)]+)\)", code)[1]))

        for y in range(-1, 2):
            for x in range(-1, 2):
                for channel in range(inputs):
                    yield from matrices[y, x, channel]
        yield from biases
        inputs = outputs * 2


def acnet(source, blocks, suffix):
    prefix = f"ACNet_F8B{blocks}{suffix}_NHWC_"

    def params(kind):
        text = source.split(prefix + kind + "[] = {", 1)[1].split("};", 1)[0]
        return iter(numbers(text))

    kernels, biases, alphas = (params(k) for k in ("kernels", "biases", "alphas"))
    inputs = 1
    for outputs in [8] * (blocks + 1) + [4]:
        # 上游按 [输出][位置][输入] 排列，转为 [位置][输入][输出]。
        rows = [[next(kernels) for _ in range(9 * inputs)] for _ in range(outputs)]
        for column in zip(*rows):
            yield from column
        for _ in range(outputs):
            yield next(biases)
        if outputs == 8:
            for _ in range(outputs):
                yield next(alphas)
        inputs = outputs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-dir", type=Path, help="平放上游原始文件的目录")
    directory = parser.parse_args().source_dir
    shaders = {
        name: read_source(directory, ANIME4K, path, digest)
        for name, (path, digest) in SHADERS.items()
    }
    source = read_source(
        directory, ACNET, "core/include/AC/Core/Model/Param/ACNet.p",
        "982de63c9467213a62992620da5e8d0ba1d50f4081fc714ca7c4add66f6348da",
    )
    acnet_license = read_source(
        directory, ACNET, "LICENSE-MIT",
        "463d86a19050e64d40866a1a2da87ac0f5de5d12adb2eb35e9a4981e669a9c14",
    )
    preamble = shaders["anime4k_s"].split("//!DESC", 1)[0]
    anime_license = re.sub(r"^// ?", "", preamble, flags=re.MULTILINE)
    licenses = (
        f"{ANIME4K}\n\n{anime_license.strip()}\n\n"
        f"{ACNET}\n\n{acnet_license.strip()}\n"
    )

    models = {name: anime4k(text, "_l" in name) for name, text in shaders.items()}
    for blocks in (4, 8):
        for suffix in ("_Box", "", "_HDN"):
            models[f"acnet{blocks}{suffix.lower()}"] = acnet(source, blocks, suffix)

    expected = {"anime4k_s": 988, "anime4k_l": 4284, "acnet4": 2748, "acnet8": 5116}
    lines = ["// tool/prepare_sr_weights.py | MIT | LICENSE", "#pragma once"]
    for name, weights in models.items():
        values = list(weights)
        # 原生侧按固定的网络形状连续读取各层，阻止截断或多余参数进入头文件。
        count = next(n for prefix, n in expected.items() if name.startswith(prefix))
        if len(values) != count:
            raise ValueError(f"{name} 参数量应为 {count}，实际为 {len(values)}")
        lines.extend(["", f"static const float {name}[] = {{"])
        for i in range(0, len(values), 8):
            lines.append("    " + ", ".join(values[i:i + 8]) + ",")
        lines.append("};")
        print(f"{name}: {len(values)}")

    OUTPUT.mkdir(parents=True, exist_ok=True)
    (OUTPUT / "weights.h").write_bytes(("\n".join(lines) + "\n").encode("ascii"))
    (OUTPUT / "LICENSE").write_bytes(licenses.encode("utf-8"))


if __name__ == "__main__":
    main()
