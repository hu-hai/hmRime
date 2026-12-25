/**
 * 全应用唯一的隐私政策链接来源。
 *
 * 约束：华为《隐私政策链接规范 FAQ》明确，隐私政策链接不能指向博客、微博、
 * GitHub（含 GitHub Pages）、云笔记等第三方内容平台，也不能是需登录/会失效的地址；
 * 必须是境内可直接访问、由开发者可长期维护的静态页。上架审核会实际打开链接。
 *
 * 换托管时只改这一行，不要在页面里再硬编码 URL。
 * 隐私政策走华为 AGC 协议服务托管（2026-12-22 更新 agreementId）；用户协议为应用内页面
 * （rawfile/legal/terms.txt），不再使用任何外部链接。
 */
export const PRIVACY_URL: string = 'https://agreement-drcn.hispace.dbankcloud.cn/index.html?lang=zh&agreementId=2107918280504132992';
