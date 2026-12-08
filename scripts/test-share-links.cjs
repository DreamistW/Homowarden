// Run with Node.js. Set HOMOWARDEN_TYPESCRIPT to the DevEco TypeScript package when needed.
// The real ArkTS parser runs locally against synthetic HTTP responses; no requests leave the process.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const ts = require(process.env.HOMOWARDEN_TYPESCRIPT || (process.env.DEVECO_CLI_CLT_PATH ? path.join(
  process.env.DEVECO_CLI_CLT_PATH, 'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript') :
  'typescript'));
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/utils/ParseLinkUtil.ets'), 'utf8');
const parser = ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;

const moved = (request, location) => ({ request, statusCode: 302, location, body: '' });
const html = (request, body) => ({ request, statusCode: 200, body });

const cases = [
  ['WeChat article', 'https://mp.weixin.qq.com/s?__biz=Example&mid=100&idx=1&sn=demo&utm_source=share',
    'https://mp.weixin.qq.com/s?__biz=Example&mid=100&idx=1&sn=demo'],
  ['WeChat Channels', 'https://channels.weixin.qq.com/finder-preview/pages/sph?id=Afyup7KEgF&share_source=copy',
    'https://channels.weixin.qq.com/finder-preview/pages/sph?id=Afyup7KEgF'],
  ['Weibo', 'https://weibo.com/2803301701/QuXiiu3mx?from=share', 'https://weibo.com/2803301701/QuXiiu3mx'],
  ['Weibo short link', 'https://t.cn/demo', 'https://m.weibo.cn/status/QuXiiu3mx', [
    moved('https://t.cn/demo', 'https://m.weibo.cn/status/QuXiiu3mx?from=share')
  ]],
  ['Zhihu', 'https://www.zhihu.com/question/30522776/answer/3635628731?utm_source=share',
    'https://www.zhihu.com/question/30522776/answer/3635628731'],
  ['Xiaohongshu note', 'http://xhslink.com/o/demo',
    'https://www.xiaohongshu.com/discovery/item/6b0407d1000000002a02aea3?xsec_token=demo%3D&xsec_source=app_share', [
      moved('https://xhslink.com/o/demo', 'https://www.xiaohongshu.com/discovery/item/6b0407d1000000002a02aea3?xsec_token=demo%3D&shareRedId=tracker&xsec_source=app_share')
    ]],
  ['Xiaohongshu profile', 'https://xhslink.com/m/demo',
    'https://www.xiaohongshu.com/user/profile/5c6e04f4000000001102ac6b?xsec_token=demo', [
      moved('https://xhslink.com/m/demo', 'https://www.xiaohongshu.com/user/profile/5c6e04f4000000001102ac6b?xsec_token=demo&share_id=tracker')
    ]],
  ['Bilibili short link', 'https://b23.tv/demo', 'https://www.bilibili.com/video/BV14W4P64Eo3?p=2&t=30', [
    moved('https://b23.tv/demo', 'https://m.bilibili.com/video/BV14W4P64Eo3/?p=2&buvid=tracker&t=30&spm_id_from=share')
  ]],
  ['Bilibili direct link', 'https://www.bilibili.com/video/BV1QC3G6DEKX/?t=30&vd_source=tracker',
    'https://www.bilibili.com/video/BV1QC3G6DEKX?t=30'],
  ['Douyin slides', 'https://v.douyin.com/demo/', 'https://www.douyin.com/note/7430066574024887564', [
    moved('https://v.douyin.com/demo/', 'https://www.iesdouyin.com/share/slides/7430066574024887564/?did=tracker&mid=tracker&u_code=tracker&utm_source=copy')
  ]],
  ['Douyin video', 'https://www.douyin.com/video/7572137081724485746?enter_from=share',
    'https://www.douyin.com/video/7572137081724485746'],
  ['Kuaishou', 'https://v.kuaishou.com/demo', 'https://v.m.chenzhongtech.com/fw/photo/3x3vgh9gnd6x67a?shareToken=demo', [
    moved('https://v.kuaishou.com/demo', 'https://v.m.chenzhongtech.com/fw/photo/3x3vgh9gnd6x67a?shareId=tracker&shareToken=demo')
  ]],
  ['Tencent Video', 'https://v.qq.com/x/cover/mzc002007knmh3g/g3500ey0bd4.html?utm_source=copy',
    'https://v.qq.com/x/cover/mzc002007knmh3g/g3500ey0bd4.html'],
  ['iQIYI', 'https://www.iqiyi.com/v_1ybrgtjzqdw.html?share_source=copy', 'https://www.iqiyi.com/v_1ybrgtjzqdw.html'],
  ['Youku', 'https://v.youku.com/v_show/id_XMTkyMDY3NDcy.html?playMode=normal&refer=tracker&scene=long&sharekey=tracker',
    'https://v.youku.com/v_show/id_XMTkyMDY3NDcy.html?playMode=normal&scene=long'],
  ['YouTube', 'https://youtu.be/jNQXAC9IVRw?t=10&si=tracker', 'https://www.youtube.com/watch?v=jNQXAC9IVRw&t=10'],
  ['Goofish profile', 'https://m.tb.cn/h.profile?tk=demo', 'https://www.goofish.com/personal?userId=12345', [
    html('https://m.tb.cn/h.profile?tk=demo', "var status = 'true'; var url = 'https://pages.goofish.com/sharexy?userid=12345&amp;bft=personal&amp;ut_sk=tracker';")
  ]],
  ['Goofish item', 'https://www.goofish.com/item?id=959640115874&spm=tracker', 'https://www.goofish.com/item?id=959640115874'],
  ['Taobao: multiple hops', 'https://m.tb.cn/h.product', 'https://item.taobao.com/item.htm?id=532034800285&skuId=123#detail', [
    html('https://m.tb.cn/h.product', "var url = 'https://s.click.taobao.com/t?srItem=1&amp;e=demo';"),
    moved('https://s.click.taobao.com/t?srItem=1&e=demo', 'https://item.taobao.com/item.htm?id=532034800285&skuId=123&spm=tracker#detail')
  ]],
  ['Taobao: opaque affiliate link', 'https://m.tb.cn/h.opaque', 'https://m.tb.cn/h.opaque', [
    html('https://m.tb.cn/h.opaque', "var url = 'https://s.click.taobao.com/t?srItem=1&e=demo';"),
    html('https://s.click.taobao.com/t?srItem=1&e=demo', "var real_jump_address = 'https://s.click.taobao.com/t?srItem=1&amp;e=demo&amp;ref=tracker';")
  ]],
  ['Tmall', 'https://detail.tmall.com/item.htm?id=532034800285&skuId=123&spm=tracker',
    'https://detail.tmall.com/item.htm?id=532034800285&skuId=123'],
  ['JD short link', 'https://u.jd.com/demo', 'https://item.jd.com/100317829887.html', [
    moved('https://u.jd.com/demo', '/jda?e=demo'),
    moved('https://u.jd.com/jda?e=demo', '//item.m.jd.com/product/100317829887.html?sourceType=share')
  ]],
  ['JD: opaque app link', 'https://u.jd.com/opaque', 'https://u.jd.com/opaque', [
    html('https://u.jd.com/opaque', "var hrl='https://u.jd.com/jda?e=opaque';"),
    html('https://u.jd.com/jda?e=opaque', '<p>Open the app</p>')
  ]],
  ['Pinduoduo', 'https://mobile.yangkeduo.com/goods.html?goods_id=998636881187&refer_share_uin=tracker',
    'https://mobile.yangkeduo.com/goods.html?goods_id=998636881187'],
  ['Fallback: login', 'https://t.cn/login-example', 'https://t.cn/login-example', [
    moved('https://t.cn/login-example', 'https://visitor.passport.weibo.cn/visitor/visitor')
  ]],
  ['Fallback: homepage', 'https://xhslink.com/a/expired', 'https://xhslink.com/a/expired', [
    moved('https://xhslink.com/a/expired', 'https://www.xiaohongshu.com/')
  ]],
  ['Fallback: unknown destination', 'https://b23.tv/unknown', 'https://b23.tv/unknown', [
    moved('https://b23.tv/unknown', 'https://bilibili.com.example.test/video/BV14W4P64Eo3')
  ]],
  ['Fallback: redirect cycle', 'https://u.jd.com/cycle', 'https://u.jd.com/cycle', [
    moved('https://u.jd.com/cycle', '/cycle')
  ]]
];

function createParser(steps) {
  let fetched = 0;
  let opened = 0;
  let closed = 0;
  const exports = {};
  const http = {
    RequestMethod: { GET: 'GET' },
    HttpDataType: { STRING: 'STRING' },
    InterceptorType: { REDIRECTION: 'REDIRECTION' },
    HttpInterceptorChain: class {
      addChain(interceptors) {
        assert.equal(interceptors.length, 1);
        assert.equal(interceptors[0].interceptorType, 'REDIRECTION');
        this.interceptor = interceptors[0];
        return true;
      }
      apply(request) {
        request.interceptor = this.interceptor;
        return true;
      }
    },
    createHttp: () => {
      opened++;
      return {
        async request(address) {
          const step = steps[fetched++];
          assert.equal(address, step?.request, 'unexpected HTTP request');
          if (step.location) {
            const follow = await this.interceptor.interceptorHandle({ url: step.location });
            assert.equal(follow, false, 'redirect must be handled by the parser');
          }
          return { responseCode: step.statusCode, header: {}, result: step.body };
        },
        destroy: () => { closed++; }
      };
    }
  };
  const parseURL = (input, base) => {
    const parsed = new URL(input, base);
    Object.defineProperty(parsed, 'params', { get: () => parsed.searchParams });
    return parsed;
  };
  const modules = { '@kit.ArkTS': { url: { URL: { parseURL } } }, '@kit.NetworkKit': { http } };
  vm.runInNewContext(parser, { exports, require: name => modules[name] });
  return { links: exports, verify: () => {
    assert.equal(fetched, steps.length);
    assert.equal(opened, steps.length);
    assert.equal(closed, opened);
  } };
}

async function main() {
  const rows = ['| Platform | Before | After |', '| --- | --- | --- |'];
  for (const [platform, before, expected, steps = []] of cases) {
    const { links, verify } = createParser(steps);
    const text = `「${before}」 share text`;
    assert.equal(await links.getShareLink(text), before, platform);
    const after = await links.getFullLink(before);
    assert.equal(after, expected, platform);
    assert.equal(await links.replaceOutputText(text, after), `「${expected}」 share text`, platform);
    verify();
    rows.push(`| ${platform} | \`${before}\` | \`${after}\` |`);
  }
  console.log(rows.join('\n'));
  console.log(`\n${cases.length} simulated cases passed`);
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
