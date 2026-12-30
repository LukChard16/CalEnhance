# CalEnhance

日历年视图增强插件：在农历下方增加节假日 / 节气第二行，并把事件灰点下移。所有字号、高度、宽度、偏移与颜色均可在系统设置页「设置 > CalEnhance」自由调整（PreferenceLoader + PreferenceBundle）。

## 当前版本：0.2.5

0.2.5 新功能：

- 今天格红色实心圆改为竖向胶囊（高度 45–85 可调，默认 60），数字 / 农历 / 节假日三行全部落在胶囊内不再被裁切
- 今天格颜色独立三组（节日 / 节气 / 分隔符），不再写死白色，默认白保证红底可读
- 新增「胶囊内显示农历」开关

历史修复（本版全部包含）：

- 0.2.4 修复设置页三个颜色格子全部显示红色的问题（各自读取初始化 specifier 默认值，不再串色）
- 0.2.3「最多显示条数」滑块改为「同日显示两条」二选一开关
- 0.2.1 偏好读取改为 `jbroot()` 磁盘 plist + 广播刷新通知，开关 / 数值改动即时生效

## 环境与依赖

- iOS 15.0 及以上
- Theos（roothide 方案）
- `mobilesubstrate`、`firmware (>= 15.0)`
- 架构：arm64 + arm64e 双架构，deb `Architecture: iphoneos-arm64e`

## 源码结构

| 路径 | 说明 |
|---|---|
| `Tweak.xm` | tweak 主体实现 |
| `Makefile`、`control` | Theos 构建配置与 Debian 包元信息 |
| `CalEnhance.plist` | 注入目标过滤配置 |
| `prefs/` | 设置页源码与资源（Root.plist、CERootListController、CEStepperCell、CEColorCell） |
| `layout/` | 打包布局（PreferenceLoader 配置与预编译的 PreferenceBundle） |

## 构建

在配置好 Theos 与 roothide 工具链的环境下执行：

```bash
make FINALPACKAGE=1
```

偏好设置 bundle 已预编译放在 `layout/`（见 `prefs/` 子工程），打包时随 layout 一起带上。
