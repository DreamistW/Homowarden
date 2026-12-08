import { url } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';

/** 保留 HTTP 状态码，供现有错误提示分类。 */
class LinkRequestError extends Error {
  response: LinkHttpResponse;

  constructor(status: number) {
    super(`Request failed with status code ${status}`);
    this.response = { status: status };
  }
}

interface LinkHttpResponse {
  status: number;
}

/** 单次请求的状态、重定向地址和中转页正文。 */
interface ShortLinkResponse {
  status: number;
  redirect: string;
  body: string;
}

/** 抖音分享外壳上的设备、传播路径和归因字段。 */
const DOUYIN_TRACKING = /^(activity_info|did|enter_from|from_aid|from_ssr|iid|mid|share_track_info|share_version|social_share_user_id|timestamp|ts|tt_from|u_code|ug_share_id|video_share_track_ver|with_sec_did)$/i;

/** 只有已知短链或中转入口需要联网。 */
const SHORT_HOSTS = new Set<string>([
  'm.tb.cn', 'tb.cn', 's.click.taobao.com', 'b23.tv', 'bili2233.cn', 'v.douyin.com',
  'v.kuaishou.com', 'xhslink.com', 'www.xhslink.com', 't.cn', 'u.jd.com', '3.cn', 'p.pinduoduo.com'
]);

/** 只有已知平台才应用追踪字段清理；未知域名保留原查询参数。 */
const PLATFORM_TRACKING: Map<string, RegExp> = new Map<string, RegExp>([
  ['taobao.com', /^(spm|scm|ut_sk|sp_tk|short_name|share_crt_v|shareurl|un_site)$/i],
  ['tmall.com', /^(spm|scm|ut_sk|sp_tk|short_name|share_crt_v|shareurl|un_site)$/i],
  ['goofish.com', /^(spm|ut_sk|sp_tk|short_name)$/i],
  ['bilibili.com', /^(-arouter|buvid|from_spmid|is_story_h5|mid|plat_id|share_from|share_medium|share_plat|share_session_id|share_source|share_tag|spmid|spm_id_from|timestamp|unique_k|up_id|vd_source)$/i],
  ['douyin.com', DOUYIN_TRACKING],
  ['iesdouyin.com', DOUYIN_TRACKING],
  ['kuaishou.com', /^(followRefer|shareMethod|shareId|originShareId|shareUrlOpened|timestamp)$/i],
  ['chenzhongtech.com', /^(followRefer|shareMethod|shareId|originShareId|shareUrlOpened|timestamp)$/i],
  ['gifshow.com', /^(followRefer|shareMethod|shareId|originShareId|shareUrlOpened|timestamp)$/i],
  ['xiaohongshu.com', /^(xhsshare|shareRedId|share_id|apptime|appuid|app_platform|app_version|share_from_user_hidden|author_share)$/i],
  ['weibo.com', /^(from|jumpfrom|luicode|lfid|featurecode)$/i],
  ['weibo.cn', /^(from|jumpfrom|luicode|lfid|featurecode)$/i],
  ['weixin.qq.com', /^(share_source|share_medium)$/i],
  ['qq.com', /^(share_source|share_medium)$/i],
  ['zhihu.com', /^(share_code|share_source|share_medium)$/i],
  ['iqiyi.com', /^(share_from|share_source|share_medium)$/i],
  ['youku.com', /^(refer|sharekey)$/i],
  ['jd.com', /^(jxsid|cu|utm_term|sourceType|zdmcode|bbtf|shareId)$/i],
  ['yangkeduo.com', /^(share_uin|refer_share_uin|share_id|refer_share_id)$/i],
  ['pinduoduo.com', /^(share_uin|refer_share_uin|share_id|refer_share_id)$/i],
  ['youtube.com', /^(si|feature)$/i],
  ['youtu.be', /^(si|feature)$/i]
]);

/** 定位首个 HTTP(S) 链接，排除分享文案中的引号和中文标点。 */
export function findShareLink(content: string): RegExpExecArray | null {
  return /https?:\/\/[^\s\u4e00-\u9fa5<>"'【】「」『』（），。！？；：、]+/i.exec(content);
}

/** 从分享文案中提取首个 HTTP(S) 链接。 */
export async function getShareLink(content: string): Promise<string> {
  return findShareLink(content)?.[0] ?? '';
}

/** 使用系统 URL 解析相对跳转，并拒绝带账号信息的非公开链接。 */
function parseWebUrl(text: string, base?: string): url.URL | undefined {
  if (!text) {
    return undefined;
  }
  try {
    const parsed = base ? url.URL.parseURL(text, base) : url.URL.parseURL(text);
    if ((parsed.protocol === 'https:' || parsed.protocol === 'http:') && !parsed.username && !parsed.password) {
      return parsed;
    }
  } catch {
    // 无效地址不能作为下一跳。
  }
  return undefined;
}

/** 按完整域名后缀匹配平台，避免相似域名应用清理规则。 */
function getPlatform(host: string): string {
  for (const platform of PLATFORM_TRACKING.keys()) {
    if (host === platform || host.endsWith('.' + platform)) {
      return platform;
    }
  }
  return '';
}

/** 仅从闲鱼公开主页或明确标记为个人分享的页面读取数字用户 ID。 */
function getGoofishProfileUserId(link: url.URL): string {
  const path = link.pathname.replace(/\/$/, '');
  const isProfile = link.hostname === 'www.goofish.com' && path === '/personal';
  const isProfileShare = link.hostname === 'pages.goofish.com' && path === '/sharexy' &&
    link.params.get('bft') === 'personal';
  return isProfile || isProfileShare ? /[?&]userid=(\d+)(?:&|$)/i.exec(link.search)?.[1] ?? '' : '';
}

/** 从公开主页或旧历史中的分享页地址生成闲鱼原生路由。 */
export function getGoofishAppLink(link: string): string {
  const parsed = parseWebUrl(link);
  const userId = parsed ? getGoofishProfileUserId(parsed) : '';
  return userId ? `fleamarket://personalPage?userid=${userId}` : '';
}

/** 仅统一已确认等价的内容页路径，不丢弃分集、规格等业务参数。 */
function getCanonicalPath(link: url.URL, platform: string): string {
  if (platform === 'bilibili.com' && /^\/video\/(?:BV[\da-z]+|av\d+)\/?$/i.test(link.pathname)) {
    return 'https://www.bilibili.com' + link.pathname.replace(/\/$/, '');
  }
  const douyin = platform === 'iesdouyin.com' || platform === 'douyin.com' ?
    /^\/share\/(video|slides|note)\/(\d+)\/?$/.exec(link.pathname) : null;
  if (douyin) {
    return `https://www.douyin.com/${douyin[1] === 'video' ? 'video' : 'note'}/${douyin[2]}`;
  }
  const sku = platform === 'jd.com' && link.hostname === 'item.m.jd.com' ?
    /^\/product\/(\d+)\.html$/.exec(link.pathname)?.[1] : undefined;
  if (sku) {
    return `https://item.jd.com/${sku}.html`;
  }
  return link.origin + link.pathname;
}

/** 只删除已知归因参数，原样保留其他参数、编码、顺序和锚点。 */
function cleanContentUrl(link: url.URL): string {
  const platform = getPlatform(link.hostname);
  const tracking = PLATFORM_TRACKING.get(platform);
  if (!tracking) {
    return link.href;
  }
  if (platform === 'goofish.com') {
    const userId = getGoofishProfileUserId(link);
    if (userId) {
      return `https://www.goofish.com/personal?userId=${userId}`;
    }
  }

  const query: string[] = link.search.slice(1).split('&').filter((param: string) => {
    const key = param.split('=')[0];
    return key !== '' && !/^utm_/i.test(key) && !tracking.test(key);
  });
  let path = getCanonicalPath(link, platform);
  if (platform === 'youtu.be' && /^\/[A-Za-z0-9_-]{11}\/?$/.test(link.pathname)) {
    path = 'https://www.youtube.com/watch';
    query.unshift('v=' + link.pathname.slice(1, 12));
  } else if ((platform === 'taobao.com' || platform === 'tmall.com') && link.pathname.endsWith('/item.htm') &&
    !link.params.get('id')) {
    const itemId = /[?&](itemId|itemIds|shareDetailItemId)=(\d+)(?:&|$)/i.exec(link.search)?.[2];
    if (itemId) {
      query.unshift('id=' + itemId);
    }
  }
  return path + (query.length > 0 ? '?' + query.join('&') : '') + link.hash;
}

/** 只访问已知中转域名。快手和拼多多另有与详情页共用域名的短链路径。 */
function isShortLink(link: url.URL): boolean {
  return SHORT_HOSTS.has(link.hostname) || (getPlatform(link.hostname) === 'kuaishou.com' && link.pathname.startsWith('/f/')) ||
    (getPlatform(link.hostname) === 'yangkeduo.com' && link.pathname.startsWith('/s/'));
}

/** 平台首页、登录页和错误页不能冒充短链的原内容。 */
function isContentDestination(link: url.URL): boolean {
  const platform = getPlatform(link.hostname);
  if (link.pathname === '/watch' && platform === 'youtube.com' && !link.params.get('v')) {
    return false;
  }
  if (/\/goods2?\.html$/.test(link.pathname) && (platform === 'yangkeduo.com' || platform === 'pinduoduo.com') &&
    !link.params.get('goods_id')) {
    return false;
  }
  return platform !== '' && link.pathname !== '/' &&
    !/^(?:login|passport|visitor)\./i.test(link.hostname) &&
    !/(?:^|\/)(?:login|website-login|captcha|verify|visitor|404|error|scanError\.htm)(?:\/|$)/i.test(link.pathname);
}

/** 仅从已知中转模板读取跳转地址，不执行网页脚本。 */
function getLandingPageTarget(link: url.URL, body: string): string {
  if (link.hostname === 'm.tb.cn' || link.hostname === 'tb.cn') {
    if (/\bvar\s+status\s*=\s*['"]false['"]/i.test(body)) {
      return '';
    }
    return /\bvar\s+url\s*=\s*(['"])([^'"\s<>]+)\1/.exec(body)?.[2] ?? '';
  }
  if (link.hostname === 's.click.taobao.com') {
    return /\bvar\s+real_jump_address\s*=\s*(['"])([^'"\s<>]+)\1/.exec(body)?.[2] ?? '';
  }
  if (link.hostname === 'u.jd.com') {
    return /\bvar\s+hrl\s*=\s*(['"])([^'"\s<>]+)\1/.exec(body)?.[2] ?? '';
  }
  return '';
}

/** 在系统自动跟随前记录 Location，交给两个系统版本共用的逐跳逻辑判断。 */
async function requestShortLink(address: string): Promise<ShortLinkResponse> {
  const request = http.createHttp();
  try {
    let redirect = '';
    const chain = new http.HttpInterceptorChain();
    const interceptor: http.HttpInterceptor = {
      interceptorType: http.InterceptorType.REDIRECTION,
      interceptorHandle: async (next: http.HttpRequestContext): Promise<http.ChainContinue> => {
        redirect = next.url;
        return false;
      }
    };
    if (!chain.addChain([interceptor]) || !chain.apply(request)) {
      throw new Error('Short-link redirect interception is unavailable');
    }
    const response = await request.request(address, {
      method: http.RequestMethod.GET,
      usingCache: false,
      maxLimit: 512 * 1024,
      connectTimeout: 3000,
      readTimeout: 4000,
      expectDataType: http.HttpDataType.STRING,
      header: {
        'User-Agent': 'Mozilla/5.0 (Linux; Android 13; SM-G991B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/112.0.0.0 Mobile Safari/537.36'
      }
    });
    const location: string | undefined = response.header?.['location'] ?? response.header?.['Location'];
    return {
      status: response.responseCode,
      redirect: redirect || (typeof location === 'string' ? location : ''),
      body: typeof response.result === 'string' ? response.result : ''
    };
  } finally {
    request.destroy();
  }
}

/** 逐跳展开短链，拿到内容地址后立即停止，避免继续跳到登录或风控页面。 */
async function resolveShortLink(original: url.URL): Promise<string> {
  const visited = new Set<string>();
  let current = original;
  for (let hop = 0; hop < 5; hop++) {
    // 短链服务公开支持 HTTPS，避免把分享参数以明文发送。
    current.protocol = 'https:';
    if (visited.has(current.href)) {
      break;
    }
    visited.add(current.href);
    const response = await requestShortLink(current.href);
    if (response.status >= 400) {
      if (hop > 0) {
        return '';
      }
      throw new LinkRequestError(response.status);
    }
    const target = response.status >= 300 && response.status < 400 ? response.redirect :
      getLandingPageTarget(current, response.body).replace(/&amp;/g, '&').replace(/\\u0026/g, '&');
    const next = parseWebUrl(target, current.href);
    if (!next || next.port) {
      break;
    }
    if (!isShortLink(next)) {
      return isContentDestination(next) ? cleanContentUrl(next) : '';
    }
    // 推广页反复生成同一个不透明目标（仅附加 ref/et）时，继续请求也拿不到商品地址。
    if (current.hostname === 's.click.taobao.com' && next.origin === current.origin &&
      next.pathname === current.pathname && next.params.get('e') === current.params.get('e')) {
      break;
    }
    current = next;
  }
  return '';
}

/** 直接清洗内容链接；不透明中转未解出内容时保留原分享地址。 */
export async function getFullLink(link: string): Promise<string> {
  const parsed = parseWebUrl(link);
  if (!parsed) {
    return '';
  }
  if (parsed.port) {
    return link;
  }
  if (isShortLink(parsed)) {
    return (await resolveShortLink(parsed)) || link;
  }
  return getPlatform(parsed.hostname) ? cleanContentUrl(parsed) : link;
}

/** 将原文中的首个链接替换为转换后的地址，保留其他文案。 */
export async function replaceOutputText(originalText: string, fullLink: string): Promise<string> {
  const match = findShareLink(originalText);
  return match ? originalText.slice(0, match.index) + fullLink + originalText.slice(match.index + match[0].length) :
    originalText;
}
