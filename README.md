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
- 支持新增、查看、编辑、删除、回收站恢复和永久删除
- 支持收藏、自定义字段（文本 / 隐藏 / 布尔）、多网址和敏感条目主密码二次确认
- 支持类型、收藏、回收站及文件夹筛选和关键字搜索
- 支持创建、重命名、删除文件夹，编辑密码项时可选择归属
- 支持用户名、密码、TOTP 等常用字段快捷复制和右键菜单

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
- 保存生成历史，支持复制、单项删除和清空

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
- 支持复制完整结果或仅复制链接
- 保存分享历史，支持搜索、多选和批量删除

## 暂不支持

- 自动填充（鸿蒙系统暂未开放相关能力给三方应用）
- Passkey（通行密钥）登录与验证（鸿蒙系统暂未开放相关能力给三方应用）
- 密码健康检查
- 组织、附件等更完整的 Bitwarden 企业能力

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

- ArkTS / ArkUI / OpenHarmony API 23+
- `@ohos/axios`：Bitwarden HTTP 接口
- `@huozhiniao/argon2`：Argon2id 密钥派生
- `@abner/datastore`：偏好设置存储
- `@nzy/logger`：日志
- ZBar 原生二维码解码（仅OpenHarmony）

## 注意事项

- 本项目为 Bitwarden 的非官方 OpenHarmony 实现
- 本项目尚未经过独立安全审计，不应作为密码数据的唯一备份
- 本地数据库密钥保存在关键资产区，未申请持久化资产，卸载应用会一并清除本地数据
- 自托管服务通常需要正确的 HTTPS 配置
- Vaultwarden 的 `DOMAIN` 应设置为客户端实际访问的完整地址（包括非标准端口和子路径）。对于 `/api/config` 返回同一基础地址下 `/api`、`/identity` 标准端点的部署，应用沿用用户填写的服务器地址，兼容反向代理与容器地址不一致的情况；独立域名或自定义路径的端点仍按服务端配置解析
- 导出文件为明文密码库，请自行妥善保管并在使用后及时删除

## 赞助

如果 Homowarden 对你有帮助，欢迎通过以下方式支持作者：

- [ko-fi](https://ko-fi.com/dreamist)
- [爱发电](https://afdian.com/a/dreamist_w)

**注意**：本应用功能永久免费，不会进行遥测，也不会收集用户数据。

## License

This project is licensed under the MIT License. See the LICENSE file for details.

仓库内的第三方组件（如 ZBar、Argon2）另行遵循各自许可证。
