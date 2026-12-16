/**
 * 全应用唯一的隐私政策 / 用户协议链接来源。
 *
 * 约束：华为《隐私政策链接规范 FAQ》明确，隐私政策链接不能指向博客、微博、
 * GitHub（含 GitHub Pages）、云笔记等第三方内容平台，也不能是需登录/会失效的地址；
 * 必须是境内可直接访问、由开发者可长期维护的静态页。上架审核会实际打开链接。
 *
 * 换托管时只改这里两行，不要在页面里再硬编码 URL。
 * 隐私政策已切到华为 AGC 协议服务托管地址（2026-12-16）；用户协议改为应用内页面，不再用外部链接。
 */
export const PRIVACY_URL: string = 'https://agreement-drcn.hispace.dbankcloud.cn/index.html?lang=zh&agreementId=2106078724586751360';
// 已废弃：用户协议改为应用内页面（rawfile/legal/terms.txt），此常量仅作历史保留，禁止再用 openUrl 打开
export const TERMS_URL: string = 'https://hu-hai.github.io/hmRime/user-agreement.html';