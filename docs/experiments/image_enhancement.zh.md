# 图片增强实验

[阅读设置与效果对照](../user/automatic_reading.zh.md#漫画超分与效果对照) · [返回文档索引](../README.md)

本文记录当前实现的模型来源、预设和资源限制。实际耗时取决于图片、设备和缓存状态。比较画质时，建议固定同一页和缩放比例，在「局部放大对照」中检查文字边缘、网点和色块。记录推理耗时时请排除标有「缓存命中」的结果。

## 内置 2× 模型

Android、iOS、Windows、macOS 和 Linux 共用四款内置模型。十套权重随应用提供，后台使用 CPU 分块推理，无需下载或启用 GPU。默认模型为 Anime4K CNN S，自动超分默认关闭。开关和画质沿用单本漫画、当前设备、全局默认的设置优先级。点阅读器对照面板中「AI 2× 超分」旁的调节图标，可直接打开「内置超分模型」。引擎选择仅对本机生效，适用于所有漫画。

| 内置模型 | 处理方式 | 黑白线稿与网点 | 彩色条漫与插画 | 低清扫图 |
| --- | --- | --- | --- | --- |
| Anime4K CNN S | RGB 三通道共享亮度残差 | 普通 | 普通 | Denoise |
| Anime4K CNN L | RGB 三通道分别预测残差 | 普通 | 普通 | Denoise |
| ACNet F8B4 | 处理亮度，网络层数较少 | Box | 标准 | HDN |
| ACNet F8B8 | 处理亮度，网络层数较多 | Box | 标准 | HDN |

Anime4K 的两种规格各使用两套权重，来源为 [Anime4K v3.2](https://github.com/bloc97/Anime4K/tree/7684e9586f8dcc738af08a1cdceb024cc184f426/glsl)。ACNet 的两种规格各使用三套权重，来源为 [Anime4KCPP v3.2.0](https://github.com/TianZerL/Anime4KCPP/tree/50c5d1b99965d804eeecfab9b48acfcaffddee3d/core)。两者均采用 MIT 许可。

「超分画质」同时决定降噪预设和细节锐化强度。「均衡」沿用已选预设，锐化为 30。「原味」和「清晰」使用线稿预设，锐化分别为 0 和 60。「修复」使用低清扫图预设，锐化为 45。「自定义」可分别选择预设和 0～100 的锐化强度。

### 复现合成图对照

在已配置宿主平台 C 工具链的环境中运行以下可选测试。测试不联网，不使用用户的漫画。

```powershell
fvm flutter test --no-pub --dart-define=SR_COMPARE=true test/foundation/image_enhancement_test.dart --plain-name "合成漫画画质与耗时对照" --reporter expanded
```

测试将 1024 × 1408 的线稿、彩色图和带网点的图片缩小一半，其中网点图再经过 JPEG 压缩。各模型按对应预设和 30 的锐化强度还原原始尺寸，与像素中心对齐的双线性插值比较。每组预热一次，随后记录三次处理耗时的中位数。耗时包含解码、处理和 PNG 编码，不含读盘、缓存和屏幕绘制。RGB 通道平均绝对误差（MAE）越低表示越接近这批已知原图，不能据此判断所有漫画的主观画质。

## 外部引擎与安装

Windows x64 和 Linux x64 可选 waifu2x 或 Real-CUGAN。Android、iOS 和 macOS 仅提供内置模型，macOS 保持应用沙盒。

「外部超分引擎」按平台下载官方包，核对长度与 SHA-256 后，只安装清单内的程序、许可、2× 权重及 Windows 所需的 `vcomp140.dll`。完整包名与摘要见 [ModelRelease](../../lib/foundation/image_enhancement/model_archive.dart)。

| 引擎 | 版本 | Windows x64 包后缀 | Linux x64 包后缀 | 安装的模型族 |
| --- | --- | --- | --- | --- |
| waifu2x | 20250915 | `-windows.zip` | `-linux.zip` | CUNet、UpConv 动漫、UpConv 照片 |
| Real-CUGAN | 20220728 | `-windows.zip` | `-ubuntu.zip` | SE、Pro、Nose |

两个工具都使用 Vulkan。Linux 还需满足 `libgomp` 等运行库依赖。手动安装时，在「高级设置」选择可信程序的绝对路径。Linux 使用带执行权限的 `waifu2x-ncnn-vulkan` 或 `realcugan-ncnn-vulkan`，Windows 使用对应的 `.exe` 并保留配套 DLL。留空时依次在应用数据目录的 `sr_models/<引擎名>/` 和 `sr_models/` 查找。

### 外部模型匹配

waifu2x 的三套权重来自同一份官方 ZIP，无需另行获取模型包。

手选模型目录优先。只有将当前引擎的模型目录留空，并将超分画质设为「自定义」，才能选择与预设兼容的模型族。本机分别保存 waifu2x 和 Real-CUGAN 的模型族偏好。下表列出传给命令行工具的 `-n` 和所需权重文件名，不含扩展名。

| 引擎和模型族 | 黑白线稿 | 彩漫 | 低清扫图 |
| --- | --- | --- | --- |
| waifu2x 的 `models-cunet`、`models-upconv_7_anime_style_art_rgb`、`models-upconv_7_photo` | -1 · scale2.0x_model | 0 · noise0_scale2.0x_model | 1 · noise1_scale2.0x_model |
| Real-CUGAN 的 `models-se` | -1 · up2x-conservative | 0 · up2x-no-denoise | 1 · up2x-denoise1x |
| `models-pro` | -1 · up2x-conservative | 0 · up2x-no-denoise | 不支持 |
| `models-nose` | 0 · up2x-no-denoise | 不支持 | 不支持 |

「导入模型 ZIP 包」仅导入一个模型族的同名配对 `.bin` 和 `.param` 文件，允许外层包装目录。请向发布者核实 SHA-256。压缩前后均不得超过 256 MiB，含目录最多 256 项，支持存储和 Deflate 压缩。导入到 `sr_models/<摘要>/<模型族>/` 后仍需配置程序。

## 按需处理与资源预算

- **可见页优先**。先显示原图，跳过动图。默认开启「高清页按需超分」。长边至少 1600 像素且总像素至少 150 万的页面，按原图尺寸、分图方式、缩放和屏幕像素密度判断。适屏时像素足够就保留原图，放大或手动选「AI 2× 超分」后再处理。
- **后台预处理**。翻页停稳后，按预加载数量和剩余预算处理顺读方向上已加载的图片，只写入结果缓存。按需模式跳过高清页及尺寸未知的页。快速翻页、处理较慢或内存紧张时减少或暂停预处理。自动增强不会额外取图或重跑脚本。原图数据释放后，可手动选择「重新加载本页并增强」。
- **内置模型的卷积工作区**。卷积逐行推进，每次处理的宽度最多为 128 个源像素，每层循环复用 3 行输入。四款模型的浮点工作区占用为 44,064～129,648 字节，具体取决于模型。这个范围不含原图、输出图及编码所需的内存。
- **源图与纹理**。原图数据按底层缓冲区去重，每次阅读最多保留 6 项。关闭时只留最多 4 MiB 压缩原图，方便阅读中途开启；开启后上限为 24 MiB，涵盖摘要计算、排队和执行中的数据。分块推理仍需容纳整页输出。增强纹理总量不超过 Flutter 图像缓存上限的四分之一。
- **输出限制**。内置模型的输出上限为 16 Mi 像素。低内存档（Flutter 图像缓存上限不超过 100 MiB）下所有引擎均为 8 Mi 像素。仅外部引擎在非低内存档且纹理预算足够时可放宽至 24 Mi 像素（RGBA 96 MiB），超出 16 Mi 像素的输出只接受不超过 8 位的 PNG。输出单边上限为桌面端 16384 像素、移动端 8192 像素。缓存恢复也受预算限制。
- **缓存与失败处理**。结果按原图、引擎、模型、倍率、预设和锐化强度区分，保存在缓存目录的 `sr_cache/`。默认磁盘上限为桌面端 512 MiB、移动端 256 MiB。清理图像增强缓存不会删除模型。超限或失败时保留原图，同一引擎和模型连续推理失败三次会暂停，切换引擎或重开阅读器后可重试。
