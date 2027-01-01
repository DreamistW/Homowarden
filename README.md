# Homowarden

[中文](README.md) | [English](README.en.md)

Homowarden 是面向 HarmonyOS / OpenHarmony 的 Bitwarden 非官方客户端，使用 ArkTS 开发，支持手机、平板和 2in1 设备。它支持官方服务器及自托管服务器，采用端到端加密保障数据安全。

好消息：本应用已经上架华为应用市场(AppGallery)，欢迎下载体验

<a href="https://appgallery.huawei.com/app/detail?id=com.dreamist.homowarden&channelId=SHARE&source=appshare" target="_blank"><img src="./Huawei_AppGallery_white_badge_EN.png" width="300" /></a>

## 功能特性

### 账户与认证

- 支持 `bitwarden.com`、`bitwarden.eu` 和自托管 Vaultwarden 服务
- 支持两步验证（验证器 App、邮箱验证码）
- 支持新设备邮箱验证
- 支持记住邮箱
- 防止登录、验证等认证请求重复提交

### 密码库

- 从服务端同步密码库到本地加密数据库
- 本地关系型数据库缓存，敏感字段加密存储，支持离线查看与搜索
- 支持登录项、安全笔记、卡片、身份信息
- 新建登录项时，网址可留空
- 支持新增、查看、编辑、删除、回收站恢复和永久删除
- 支持收藏、自定义字段（文本 / 隐藏 / 布尔）、多网址和敏感条目主密码二次确认
- 支持类型、收藏、回收站及文件夹筛选和关键字搜索
- 支持创建、重命名、删除文件夹，编辑密码项时可选择归属
- 同步有权访问的组织条目，支持按组织或集合筛选，并在详情中查看所属集合
- 组织条目的密码可见性及编辑、删除和恢复操作遵循服务端权限
- 支持用户名、密码、TOTP 等常用字段快捷复制和右键菜单

### Bitwarden Send

- 支持创建、编辑、停用和删除加密的文本与文件 Send，可复制链接或通过系统分享发送给他人
- 支持设置、修改或移除访问密码，设置访问次数上限、过期时间和自动删除时间
- 支持隐藏发送者邮箱，文本 Send 可设为默认隐藏正文
- 文件在上传前加密；能否创建文件 Send 取决于服务器支持和账号权限，也受服务器上传限制和存储配额约束

### TOTP

- 在登录项详情和独立列表中查看动态验证码
- 解析 `otpauth://` 链接并提取密钥
- 支持手动输入、粘贴录入
- 支持相机扫码，以及从相册图片识别二维码

### 密码与用户名生成器

- 使用系统安全随机源生成密码
- 支持长度、大小写字母、数字、符号和最小字符数配置
- 支持随机单词用户名和邮箱别名
- 可在新增或编辑登录项时直接生成并回填
- 保存生成历史，支持复制、单项删除和清空，分栏布局中实时刷新

### 数据导入与导出

- 支持导入明文 Bitwarden JSON / CSV 文件，导入前预览条目数量
- 支持导出个人密码库为明文 Bitwarden JSON / CSV
- 导出前需验证主密码，导出内容包含明文密码，应用会提示妥善保管
- 仅处理受支持的条目与字段，暂不支持加密 JSON 导入

### 多设备与交互

- 支持手机、平板、电脑使用
- 手机使用悬浮底部导航，宽屏设备使用侧栏导航
- 平板横屏和大窗口使用密码库列表 / 详情分栏布局
- 支持键盘提交、列表快捷操作和未保存修改离开确认
- 支持桌面长按快捷入口（TOTP、生成器、安心分享），登录后可用
- 支持添加 2×4 桌面快捷卡片，可直接打开密码库、TOTP、生成器、Send 或安心分享
- 支持界面语言（中文 / English）与界面颜色（浅色 / 深色）设置，可跟随系统并响应系统语言与深色模式变化
- 支持无障碍屏幕朗读
- 支持创建一个应用分身，分别保存账号与本地数据
- 电脑端支持托盘后台常驻（仅HarmonyOS支持）

### 安全能力

- 本地数据库密钥保存在关键资产区，敏感数据加密落盘
- 主密码解锁、生物识别解锁（锁屏密码 / 指纹 / 人脸）和自动锁定
- 支持截屏保护和后台隐私遮罩
- 注销时清理本地密码库、生成历史和登录凭据
- 支持全局防窥保护，避免他人查看到应用内容（仅HarmonyOS支持）

### 安心分享

- 清洗常见平台分享链接中的跟踪参数并提取链接
- 支持直接打开清洗结果和分享历史中的链接；闲鱼主页链接优先尝试打开闲鱼 App，失败时回退到网页
- 支持复制完整结果或仅复制链接
- 保存分享历史，支持搜索、多选和批量删除，分栏布局中实时刷新

## 暂不支持

- 自动填充（鸿蒙系统暂未开放相关能力给三方应用）
- Passkey（通行密钥）登录与验证（鸿蒙系统暂未开放相关能力给三方应用）
- 密码健康检查
- 组织和集合的管理（如创建集合、管理成员），以及新建组织条目或调整条目所属集合
- 密码库条目的附件

## 项目结构

```text
.
├── AppScope/                    # 应用级配置（包名、版本、分身模式）
├── entry/
│   └── src/main/
│       ├── ets/
│       │   ├── component/       # UI 组件
│       │   ├── domain/          # 领域展示映射
│       │   ├── entryability/    # 应用入口 Ability
│       │   ├── entrybackupability/ # 备份扩展入口
│       │   ├── localization/    # 语言状态与本地化工具
│       │   ├── model/           # 数据模型
│       │   ├── network/         # Bitwarden 网络接口与端点解析
│       │   ├── pages/           # 页面
│       │   ├── utils/           # 加解密、数据库、资产、二维码、链接解析等工具
│       │   └── viewmodel/       # 页面状态与业务逻辑
│       ├── cpp/                 # ZBar 二维码解码原生模块（libqrscanner）
│       └── resources/           # 资源、字符串、路由与快捷方式配置
├── third_party/                 # Argon2 Har 包与 ZBar 源码
├── scripts/                     # 本地化目录与打补丁脚本
├── .github/                     # 构建发布工作流与发布说明
└── build-profile.example.json5  # 本地构建模板（不含签名）
```

## 项目依赖

- ArkTS / ArkUI / OpenHarmony API 26+
- `@ohos/axios`：Bitwarden HTTP 接口
- `@huozhiniao/argon2`：Argon2id 密钥派生
- `@abner/datastore`：偏好设置存储
- `@nzy/logger`：日志
- ZBar 原生二维码解码（仅OpenHarmony）

## OpenHarmony CI 工具链

OpenHarmony 发布工作流使用 API 26（平台版本 26.0.0）公共 SDK 和 Linux x64 构建工具。SDK 来自华为云 OpenHarmony 7.0 Release 公共下载；Hvigor 与 OHPM 工具包来自华为云 `harmonyos/compiler/hvigor/26.0.0.621` (Beta)。脚本固定验证两个归档的 SHA-256，并在首次安装和缓存恢复后检查 SDK 元数据与工具文件。工作流通过 `actions/setup-node` 提供 Node.js 24。

## 注意事项

- 本项目为 Bitwarden 的非官方 OpenHarmony 实现
- 本项目尚未经过独立安全审计，不应作为密码数据的唯一备份
- 本地数据库密钥保存在关键资产区，未申请持久化资产，卸载应用会一并清除本地数据
- 连接自托管服务时，请填写设备可访问的完整服务器地址（如有非标准端口或子路径，也请一并填写），并确保 HTTPS 配置正确
- 导出文件为明文密码库，请自行妥善保管并在使用后及时删除

## 赞助

如果 Homowarden 对你有帮助，欢迎通过以下方式支持作者：

- [ko-fi](https://ko-fi.com/dreamist)
- [爱发电](https://afdian.com/a/dreamist_w)

**注意**：本应用功能永久免费，不会进行遥测，也不会收集用户数据。

## License

This project is licensed under the MIT License. See the LICENSE file for details.

仓库内的第三方组件（如 ZBar、Argon2）另行遵循各自许可证。
