import { hilog } from '@kit.PerformanceAnalysisKit';
import { buildLetterRows, buildSymbolRows, KeyDef, KEY_HEIGHT_VP } from '../../common/KeyboardLayout';
import { emitSoftKey, requestHideKeyboard } from '../../common/KeyboardBus';

const DOMAIN: number = 0x0A21;
const TAG: string = 'HmRime/Keyboard';

@Entry
@Component
struct KeyboardPage {
  @State rows: KeyDef[][] = buildLetterRows();
  @State letterLayer: boolean = true;
  @State shift: boolean = false;
  @State caps: boolean = false;
  @State dark: boolean = true;

  build() {
    Column() {
      ForEach(this.rows, (row: KeyDef[]) => {
        Row() {
          ForEach(row, (k: KeyDef) => {
            this.KeyButton(k)
          }, (k: KeyDef, idx: number) => `${k.label}-${idx}`)
        }
        .width('100%')
        .height(KEY_HEIGHT_VP)
        .margin({ bottom: 6 })
      }, (row: KeyDef[], idx: number) => `row-${idx}`)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 8, right: 8, top: 8, bottom: 8 })
    .backgroundColor(this.dark ? '#1F1F23' : '#E8E8EC')
  }

  @Builder
  KeyButton(k: KeyDef) {
    Text(this.labelOf(k))
      .fontSize(16)
      .fontColor(this.dark ? '#F2F2F5' : '#1A1A1A')
      .textAlign(TextAlign.Center)
      .layoutWeight(k.weight)
      .height('100%')
      .borderRadius(6)
      .backgroundColor(this.bgOf(k))
      .margin({ left: 3, right: 3 })
      .onClick(() => {
        this.onKey(k)
      })
  }

  private labelOf(k: KeyDef): string {
    if (k.base === undefined || k.base === '') {
      return k.label;
    }
    if (this.shift !== this.caps) {
      return k.base.toUpperCase();
    }
    return k.base;
  }

  private bgOf(k: KeyDef): string {
    const isFn: boolean = k.action !== '';
    if (isFn) {
      if ((k.action === 'shift' && this.shift) || (k.action === 'caps' && this.caps)) {
        return this.dark ? '#0A6CFF' : '#0A6CFF';
      }
      return this.dark ? '#2C2C33' : '#D2D2D9';
    }
    return this.dark ? '#34343C' : '#FFFFFF';
  }

  private onKey(k: KeyDef): void {
    hilog.info(DOMAIN, TAG, 'soft key %{public}s action=%{public}s shift=%{public}s caps=%{public}s',
      k.label, k.action, String(this.shift), String(this.caps));

    if (k.action === 'hide') {
      requestHideKeyboard();
      return;
    }
    if (k.action === 'shift') {
      this.shift = !this.shift;
      return;
    }
    if (k.action === 'caps') {
      this.caps = !this.caps;
      return;
    }
    if (k.action === 'layer') {
      this.letterLayer = !this.letterLayer;
      this.rows = this.letterLayer ? buildLetterRows() : buildSymbolRows();
      return;
    }

    emitSoftKey(k, this.shift !== this.caps, this.caps);
    if (this.shift && this.shift !== this.caps) {
      // 单击 Shift 只作用于下一个字符
      this.shift = false;
    }
  }
}