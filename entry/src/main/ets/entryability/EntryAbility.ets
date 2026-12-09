import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import fs from '@ohos.file.fs';
import { hilog } from '@kit.PerformanceAnalysisKit';
import libhmrime from 'libhmrime.so';
import { loadSettings, publishSettings, subscribeSettingsRequest } from '../common/Settings';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    // lua 插件自检：只跑 setup() 注册模块，不部署、不起会话，几毫秒返回。
    // 用来回答"librime-lua 到底有没有注册进引擎"，结果直接进日志。
    try {
      const result: string = libhmrime.probeLua();
      hilog.info(DOMAIN, TAG, 'lua probe: %{public}s', result);
      // 同时落盘一份：hilog 环形缓冲容易被刷屏冲掉，文件更可靠（hdc 能读应用 files 目录）
      const path: string = `${this.context.filesDir}/lua-probe.txt`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, result);
      fs.closeSync(file);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'lua probe failed');
    }
    // 输入法扩展首次启动时自己的沙箱里没有设置文件，会发请求；这里把我这份回给它。
    subscribeSettingsRequest(() => {
      // 先按盘上的文件刷新一次，避免回给扩展的是内存里的默认值
      publishSettings(loadSettings(this.context));
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Settings');
    // 部署词典表要几十秒到几分钟，锁屏/息屏会冻结进程把部署打断，这里保持亮屏
    try {
      windowStage.getMainWindowSync().setWindowKeepScreenOn(true);
    } catch (e) {
      hilog.warn(0x0A21, 'HmRime/Entry', 'keep screen on failed');
    }
  }
}
