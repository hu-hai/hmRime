/**
 * 首启「用户协议与隐私政策」弹窗（上架合规阻塞项）。
 *
 * 约束（来自 docs/上架准备.md 第 32 行）：
 * - 同意前不得初始化 Rime 引擎、不得读/写用户数据；所以这个组件不碰
 *   Settings/RimeEngine/EngineData，只读写自己的 privacy-ack.json。
 * - 同意状态落 `<filesDir>/privacy-ack.json`，带 policyVersion：
 *   政策更新时把 POLICY_VERSION 改成新日期，旧同意记录自动失效、再次弹出。
 * - 「不同意」只能退出应用（terminateSelf），不能进设置页。
 *
 * 组件本身是普通 @Component（不是 @Entry），由 pages/Settings.ets 在首屏承载，
 * 这样 EntryAbility 仍然只 loadContent('pages/Settings')，不必改 entryability。
 *
 * 政策/协议 URL 统一来自 common/Links.ets：华为《隐私政策链接规范 FAQ》禁止
 * 链接指向博客、微博、GitHub、云笔记等第三方内容平台。
 *
 * 《用户协议》已改应用内页（rawfile/legal/terms.txt），所以这里不再外链协议 URL：
 * 点击只回调 onOpenTerms，由宿主页面（pages/Settings.ets）展示本地协议页。
 */
import { common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import fs from '@ohos.file.fs';
import { PRIVACY_URL } from '../common/Links';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Privacy';

/** 改这个日期即视为政策更新，已同意的用户会再次看到弹窗 */
export const POLICY_VERSION: string = '2026-12-10';
const ACK_FILE: string = 'privacy-ack.json';

/** privacy-ack.json 的结构；只记版本和时间，不记任何设备/用户信息 */
interface PrivacyAck {
  policyVersion: string;
  at: string;
}

export function ackFilePath(ctx: common.Context): string {
  return `${ctx.filesDir}/${ACK_FILE}`;
}

/**
 * 是否已经同意过「当前版本」的政策。
 * 读文件失败一律当成未同意（宁可多弹一次，不可漏弹）。
 */
export function privacyAcknowledged(ctx: common.Context): boolean {
  const path: string = ackFilePath(ctx);
  try {
    if (!fs.accessSync(path)) {
      return false;
    }
    const text: string = fs.readTextSync(path);
    const ack: PrivacyAck = JSON.parse(text) as PrivacyAck;
    return ack.policyVersion === POLICY_VERSION;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read ack failed: %{public}s', (e as Error).message);
    return false;
  }
}

/** 记下同意：policyVersion + 本地时间，写失败也不阻塞用户（下次还会弹） */
export function savePrivacyAck(ctx: common.Context): boolean {
  const ack: PrivacyAck = { policyVersion: POLICY_VERSION, at: new Date().toISOString() };
  try {
    const file = fs.openSync(ackFilePath(ctx), fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, JSON.stringify(ack));
    fs.closeSync(file);
    hilog.info(DOMAIN, TAG, 'privacy ack saved version=%{public}s', POLICY_VERSION);
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'save ack failed: %{public}s', (e as Error).message);
    return false;
  }
}

/** 用浏览器打开政策页面；没有浏览器/被拒时只记日志，不影响弹窗继续可用 */
export function openExternalUrl(ctx: common.UIAbilityContext, url: string): void {
  const want: Want = {
    action: 'ohos.want.action.viewData',
    entities: ['entity.system.browsable'],
    uri: url
  };
  ctx.startAbility(want).then(() => {
    hilog.info(DOMAIN, TAG, 'opened %{public}s', url);
  }).catch((err: BusinessError) => {
    hilog.warn(DOMAIN, TAG, 'open %{public}s failed: %{public}d', url, err.code);
  });
}

@Component
export struct PrivacyGate {
  onAgree: () => void = () => {};
  onReject: () => void = () => {};
  /** 点《用户协议》：由宿主展示应用内协议页（不再跳外部浏览器） */
  onOpenTerms: () => void = () => {};

  private open(url: string): void {
    openExternalUrl(getContext(this) as common.UIAbilityContext, url);
  }

  build() {
    Column() {
      Column() {
        Text('用户协议与隐私政策')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .width('100%')
          .margin({ bottom: 14 })

        Text('橙子Rime输入法完全在本机运行，不收集、不上传你的输入内容。')
          .fontSize(15)
          .fontColor('#3C4043')
          .width('100%')
          .lineHeight(24)
          .margin({ bottom: 16 })

        Text('同意前，我们不会启动输入引擎，也不会读写任何用户数据。')
          .fontSize(13)
          .fontColor('#5F6368')
          .width('100%')
          .lineHeight(20)
          .margin({ bottom: 18 })

        Row({ space: 6 }) {
          Text('请阅读').fontSize(14).fontColor('#5F6368')
          Text('《隐私政策》').fontSize(14).fontColor('#C25A00')
            .decoration({ type: TextDecorationType.Underline })
            .onClick(() => { this.open(PRIVACY_URL); })
          Text('与').fontSize(14).fontColor('#5F6368')
          Text('《用户协议》').fontSize(14).fontColor('#C25A00')
            .decoration({ type: TextDecorationType.Underline })
            .onClick(() => { this.onOpenTerms(); })
        }.width('100%').margin({ bottom: 26 })

        Row({ space: 12 }) {
          Button('不同意')
            .fontSize(15)
            .height(40)
            .layoutWeight(1)
            .backgroundColor('#E8EAED')
            .fontColor('#3C4043')
            .onClick(() => { this.onReject(); })
          Button('同意并继续')
            .fontSize(15)
            .height(40)
            .layoutWeight(1)
            .backgroundColor('#FF7A00')
            .fontColor(Color.White)
            .onClick(() => { this.onAgree(); })
        }.width('100%')

        Text('点击「同意并继续」即表示你已阅读并同意上述政策。')
          .fontSize(11)
          .fontColor('#9AA0A6')
          .width('100%')
          .margin({ top: 12 })
      }
      .width('100%')
      .constraintSize({ maxWidth: 560 })
      .padding(28)
      .backgroundColor(Color.White)
      .borderRadius(16)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding({ left: 24, right: 24 })
    .backgroundColor('#F5F6F7')
  }
}