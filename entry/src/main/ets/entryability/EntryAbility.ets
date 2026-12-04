import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index');
  }
}
