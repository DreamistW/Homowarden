// 此脚本会根据 base 目录生成并覆盖 zh_Hans 目录下的 string.json。
// 缺失的中文翻译会回退到 base 文案；键一致性校验仅比较生成结果，无法发现中文漏译或译文错误。
import fs from 'node:fs';
import path from 'node:path';

const root = path.resolve(import.meta.dirname, '..');
const basePath = path.join(root, 'entry/src/main/resources/base/element/string.json');
const base = JSON.parse(fs.readFileSync(basePath, 'utf8'));
const zh = {
  module_desc:'Homowarden 密码管理器',EntryAbility_desc:'Homowarden',EntryAbility_label:'Homowarden',camera_permission_reason:'需要使用相机扫描 TOTP 二维码',
  common_none:'无',common_other:'其他',common_confirm:'确认',common_cancel:'取消',common_edit:'编辑',common_delete:'删除',common_restore:'还原',common_copy:'复制',common_share:'分享',common_search:'搜索',common_loading:'加载中…',common_pull_to_refresh:'下拉刷新',common_refreshing:'正在刷新…',common_saving:'保存中…',common_yes:'是',common_no:'否',common_unknown:'未知',common_version:'版本',common_success:'操作成功',common_delete_success:'删除成功',common_select_all:'全选',common_deselect_all:'全不选',common_back_exit:'再按一次退出',common_lock_now:'立即锁定',common_history:'历史',accessibility_clear:'清除',accessibility_show:'显示内容',accessibility_hide:'隐藏内容',accessibility_open_website:'打开网站',accessibility_copy_totp:'复制验证码',accessibility_clear_totp:'清除 TOTP 密钥',accessibility_scan_totp:'扫描 TOTP 二维码',
  nav_vault:'密码库',nav_totp:'TOTP',nav_share:'安心分享',nav_settings:'设置',
  login_email:'邮箱',login_email_placeholder:'请输入邮箱',login_password:'密码',login_password_placeholder:'请输入密码',login_remember_email:'记住邮箱',login_select_server:'选择服务器',login_domain_placeholder:'输入域名或 IP 地址',login_action:'登录',login_in_progress:'登录中…',login_two_factor_title:'两步验证',login_two_factor_prompt:'请输入两步验证码',login_passkey_prompt:'请使用系统通行密钥完成验证',login_new_device_title:'新设备验证',login_new_device_prompt:'请输入邮件中的新设备验证码',login_enter:'请输入',login_remember_me:'记住我',login_send_email_code:'发送验证码到邮箱',login_status_logged_in:'已登录',login_status_logged_out:'未登录',login_success:'登录成功',login_code_sent:'验证码已发送',login_provider_passkey:'通行密钥',login_provider_email:'电子邮箱',login_provider_authenticator:'验证器',login_error_email_required:'请输入邮箱地址。',login_error_password_required:'请输入密码。',login_error_server_required:'请输入自托管服务器地址。',login_error_prelogin_failed:'无法连接服务器，请检查网络和服务器地址。',login_error_failed:'登录失败，请检查凭据和服务器连接。',login_error_two_factor_unsupported:'当前账号启用了不受支持的两步验证方式。',login_error_passkey_failed:'通行密钥验证失败，请改用验证码或重试。',login_error_verification_required:'当前没有待完成的登录验证。',login_error_code_required:'请输入验证码。',login_error_code_invalid:'验证码无效。',login_error_code_send_failed:'发送验证码失败。',login_feedback:'遇到问题?点我反馈',server_official:'Bitwarden',server_self_hosted:'自托管',
  unlock_locked_prompt:'密码库已锁定，请输入主密码',unlock_master_password:'主密码解锁',unlock_biometrics:'生物识别解锁',unlock_logout:'注销',unlock_biometrics_disabled:'未开启生物识别',unlock_enter_master_password:'请输入主密码',unlock_parameters_failed:'获取参数失败，请重新登录',unlock_wrong_password:'主密码错误',unlock_verification_failed:'验证失败，请重试',unlock_auth_title:'请进行身份认证',unlock_biometric_failed:'生物认证失败',unlock_biometric_start_failed:'生物识别启动失败',
  vault_title:'密码库',vault_search_placeholder:'搜索密码项',vault_empty:'暂无密码项',vault_sync_failed_local:'同步失败，已显示本地数据',vault_filter_all:'全部（%1$d）',vault_filter_logins:'登录（%1$d）',vault_filter_notes:'笔记（%1$d）',vault_filter_cards:'支付卡（%1$d）',vault_filter_identities:'身份（%1$d）',vault_filter_favorites:'收藏（%1$d）',vault_filter_trash:'回收站（%1$d）',vault_type_login:'登录',vault_type_note:'安全笔记',vault_type_card:'支付卡',vault_type_identity:'身份',vault_type_unknown:'未知密码项类型',vault_decryption_failed_name:'无法解密的条目',vault_decryption_failed_subtitle:'解密失败',vault_refresh_success:'密码库刷新成功',vault_refresh_failed:'密码库刷新失败',
  cipher_add_title:'添加密码项',cipher_type:'类型',cipher_item_name:'项目名称',cipher_login_info:'登录信息',cipher_username:'用户名',cipher_password:'密码',cipher_website:'网站',cipher_website_example:'例如：https://example.com',cipher_notes:'备注',cipher_card_info:'卡片信息',cipher_cardholder:'持卡人姓名',cipher_number:'号码',cipher_brand:'品牌',cipher_exp_month:'过期月份',cipher_exp_year:'过期年份',cipher_security_code:'安全码',cipher_identity_title:'称呼',cipher_first_name:'名',cipher_middle_name:'中间名',cipher_last_name:'姓',cipher_company:'公司',cipher_ssn:'社会保障号码',cipher_passport:'护照号码',cipher_license:'许可证号码',cipher_email:'电子邮箱',cipher_phone:'电话',cipher_address1:'地址 1',cipher_address2:'地址 2',cipher_address3:'地址 3',cipher_city:'市/镇',cipher_state:'州/省',cipher_postal_code:'邮政编码',cipher_country:'国家',cipher_metadata:'元数据',cipher_created:'创建时间',cipher_modified:'修改时间',cipher_deleted:'删除时间',cipher_reprompt:'主密码重新提示',cipher_delete_title:'删除密码项',cipher_delete_forever_confirm:'确定要彻底删除“%1$s”吗？',cipher_move_trash_confirm:'确定要将“%1$s”移入回收站吗？',cipher_name_required:'请输入名称',cipher_create_success:'创建成功',cipher_discard_changes_confirm:'确认返回吗？当前变更会丢失',cipher_use_generated:'使用',
  cipher_custom_fields:'自定义字段',cipher_field_type:'字段类型',cipher_field_type_text:'文本型',cipher_field_type_hidden:'隐藏型',cipher_field_type_boolean:'布尔型',cipher_add_field:'添加字段',cipher_field_name:'字段名称',cipher_field_value:'值',accessibility_remove_field:'移除字段',cipher_add_website:'添加网站',cipher_detail_title:'密码项详情',identity_mr:'先生',identity_mrs:'夫人',identity_ms:'女士',identity_mx:'Mx',identity_dr:'博士',card_visa:'Visa',card_mastercard:'Mastercard',card_amex:'American Express',card_discover:'Discover',card_diners:'Diners Club',card_jcb:'JCB',card_maestro:'Maestro',card_unionpay:'UnionPay',card_rupay:'RuPay',
  totp_title:'验证码',totp_empty:'暂无验证码',totp_scan_success:'已为 %1$s 录入 TOTP',totp_entered:'已录入 TOTP 密钥',totp_not_entered:'未录入 TOTP 密钥',totp_invalid:'无效的验证码',totp_copied:'已复制',totp_copy_failed:'复制失败',totp_seconds:'%1$d 秒',totp_master_title:'主密码验证',totp_master_prompt:'请输入主密码以查看此密码项',totp_import_image:'从图片导入',totp_import_success:'导入密钥成功',totp_import_failed:'导入密钥失败，错误信息：%1$s',totp_import_failed_invalid_uri:'导入密钥失败，错误信息：未找到有效的 TOTP 密钥',totp_import_failed_no_qr:'导入密钥失败，错误信息：图片中未识别到有效的 TOTP 二维码',
  share_input_title:'粘贴分享链接',share_help:'将分享链接粘贴到这里，可去除链接中的跟踪信息。目前支持淘宝、京东、哔哩哔哩、小红书、抖音等平台。',share_convert:'转换',share_output_title:'转换后的链接',share_copy_full:'复制完整内容',share_copy_link:'仅复制链接',share_full:'分享完整内容',share_link:'仅分享链接',share_no_link:'没有发现分享链接',share_convert_first:'请先转换分享链接',share_convert_success:'转换成功，已保存至历史记录',share_history_title:'分享历史',share_history_search:'搜索历史记录',share_history_empty:'暂无历史记录',share_just_now:'刚刚',share_minute_ago:'1 分钟前',share_minutes_ago:'%1$d 分钟前',share_hour_ago:'1 小时前',share_hours_ago:'%1$d 小时前',share_day_ago:'1 天前',share_days_ago:'%1$d 天前',share_history_delete_confirm:'删除这条分享记录？',history_delete_selected_confirm:'确认要删除这些记录吗？',history_selected_count:'已选择 %1$d 项',share_copy_success:'复制成功',share_copy_failed:'复制失败',share_failed:'分享失败',
  settings_security:'安全设置',settings_biometrics:'生物识别',settings_biometrics_desc:'开启后，可以使用锁屏密码、指纹或人脸解锁密码库。',settings_auto_lock:'自动锁定',settings_auto_lock_desc:'应用置于后台两分钟后自动锁定密码库。',settings_block_capture:'禁止截图和录屏',settings_block_capture_desc:'登录后在所有页面禁止截图和录屏。',settings_anti_peep:'防窥保护',settings_anti_peep_desc:'检测到窥屏风险时拉起系统防窥蒙层。',settings_account:'账户设置',settings_logged_in_as:'已登录：',settings_server:'服务器：',settings_logout_warning:'因为部分密钥数据不会随卸载自动删除，卸载应用前请务必注销登录。',settings_about:'关于',settings_author_email:'作者邮箱',settings_logout_confirm:'确定要注销登录吗？',log_export_title:'导出日志',log_export_action:'导出日志',log_export_confirm:'确定',log_export_message:'点击确定后将导出本应用的脱敏日志，你可以将日志通过以下方式发送给开发者：邮箱yume.w@outlook.com、QQ群1087498262',log_export_failed:'日志导出失败，请重试',
  error_unknown:'出现问题，请重试。',error_network:'无法连接，请检查网络后重试。',error_timeout:'请求超时，请重试。',error_auth_expired:'登录已过期，请重新登录。',error_invalid_credentials:'邮箱或密码不正确。',error_validation:'请检查输入后重试。',error_storage:'无法访问本地存储。',error_encryption:'无法处理加密数据。',error_permission:'需要授权才能继续。',error_cancelled:'操作已取消。',error_load_failed:'加载失败，请重试。',error_save_failed:'保存失败，请重试。',error_delete_failed:'删除失败，请重试。',error_share_failed:'无法分享此内容。',error_open_website:'无法打开网站。',error_kdf_unsupported:'不支持此密钥派生方式。',error_master_key_failed:'无法处理主密码。',vault_relogin_title:'重新登录',vault_relogin_message:'登录已过期，请重新登录后继续。',
  nav_generator:'生成器',generator_title:'生成器',generator_tab_password:'密码',generator_tab_username:'用户名',generator_empty:'请至少选择一种字符类型',generator_copied:'已复制',generator_cleared:'已清空',generator_history_title:'生成历史',generator_history_empty:'暂无生成历史',generator_history_clear:'清空',generator_history_delete_confirm:'删除这条记录？',generator_history_clear_confirm:'清空全部生成历史？',generator_history_type_password:'密码',generator_history_type_username:'用户名',password_length:'长度',password_uppercase:'大写字母 (A-Z)',password_lowercase:'小写字母 (a-z)',password_digits:'数字 (0-9)',password_symbols:'符号 (!@#$%^&*)',password_min_digits:'数字最小个数',password_min_symbols:'符号最小个数',username_type:'类型',username_type_email:'邮箱别名',username_type_word:'随机单词',username_email:'邮箱',username_email_placeholder:'输入邮箱',username_capitalize:'首字母大写',username_include_number:'包含数字',accessibility_generate:'生成',accessibility_copy_generated:'复制生成内容',accessibility_password_length:'密码长度',accessibility_decrease_min_digits:'减少数字最小个数',accessibility_increase_min_digits:'增加数字最小个数',accessibility_decrease_min_symbols:'减少符号最小个数',accessibility_increase_min_symbols:'增加符号最小个数',accessibility_clear_generator_history:'清空生成历史'
};

Object.assign(zh, {
  "settings_biometrics_auto_unlock": "默认使用生物识别解锁",
  "storage_reason_key_missing": "本机凭据数据库仍存在，但找不到对应的加密密钥，无法打开。",
  "storage_reason_key_read": "系统密钥仓库无法读取凭据库密钥，请解锁设备后重试。",
  "storage_reason_key_invalid": "凭据库密钥已损坏，或其保护设置不兼容。",
  "storage_reason_key_create": "无法创建或验证凭据库加密密钥。",
  "storage_reason_key_remove": "无法删除原凭据库密钥，修复未完成。",
  "storage_reason_database_check": "无法检查本机凭据数据库文件。",
  "storage_reason_database_open": "无法打开加密凭据数据库，数据库或密钥可能已失效。",
  "storage_reason_database_initialize": "无法初始化凭据数据库，或库中记录校验失败。",
  "storage_reason_database_delete": "无法清空本机凭据数据库，修复未完成。",
  "storage_reason_legacy_migration": "无法读取或迁移旧版本的登录凭据。",
  "storage_reason_preferences": "无法读取本地存储设置，请重试。",
  "storage_error_code": "系统错误码：%1$d",
  "storage_repair_action": "修复本地存储",
  "storage_repair_title": "修复本地存储？",
  "storage_repair_message": "此操作将清空本机凭据数据库、删除原密钥并生成新密钥，随后需要重新登录。服务器端的密码项不会受影响。此操作无法撤销。",
  "storage_repair_confirm": "清空并修复",
  "storage_repair_progress": "正在修复本地存储…"
});

const zhDir = path.join(root, 'entry/src/main/resources/zh_Hans/element');
fs.mkdirSync(zhDir, { recursive: true });
const zhCatalog = { string: base.string.map((item) => ({ name: item.name, value: zh[item.name] ?? item.value })) };
fs.writeFileSync(path.join(zhDir, 'string.json'), JSON.stringify(zhCatalog, null, 2) + '\n');

const baseKeys = base.string.map((item) => item.name).sort().join('\n');
const zhKeys = zhCatalog.string.map((item) => item.name).sort().join('\n');
if (baseKeys !== zhKeys) {
  throw new Error('Resource key parity check failed');
}
console.log(`Resource key parity passed: ${base.string.length} keys`);
