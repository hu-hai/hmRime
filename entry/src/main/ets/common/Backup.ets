/**
 * 用户词导出。
 *
 * librime 的学习记录是 LevelDB/binary（`<user>/xxx.userdb/`），没有可读文本格式；
 * 三方应用又拿不到"保存到下载目录"的通用入口。折中做法：把整个 userdb 目录
 * 原样复制到 `<filesDir>/export/userdb-<时间戳>/`，界面把路径显示出来，
 * 需要用电脑取的话一条 hdc 命令即可：
 *
 *   hdc file recv /data/app/el2/100/base/org.hmrime.ime/haps/entry/files/export  ./export
 *
 * 这样至少"能把学过的东西带走/备份"，不用清空学习记录去止损。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { prepareUserData } from './EngineData';
import { rimeFilesRoot } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Backup';

function stamp(): string {
  const d: Date = new Date();
  const p2 = (n: number): string => n < 10 ? `0${n}` : `${n}`;
  return `${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}-${p2(d.getHours())}${p2(d.getMinutes())}${p2(d.getSeconds())}`;
}

function copyDir(src: string, dst: string): number {
  let n: number = 0;
  try {
    fs.mkdirSync(dst, true);
  } catch (e) {
    // 已存在
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(src);
  } catch (e) {
    return 0;
  }
  for (const name of names) {
    const s: string = `${src}/${name}`;
    const d: string = `${dst}/${name}`;
    try {
      if (fs.statSync(s).isDirectory()) {
        n += copyDir(s, d);
      } else {
        fs.copyFileSync(s, d);
        n++;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'copy %{public}s failed: %{public}s', name, (e as Error).message);
    }
  }
  return n;
}

/**
 * 导出用户词库目录。
 *
 * @returns 导出目录路径；没有可导出的学习数据时返回空串
 */
export function exportUserDict(context: common.Context): string {
  const userDir: string = prepareUserData(context);
  const dst: string = `${rimeFilesRoot(context)}/export/userdb-${stamp()}`;
  let names: string[] = [];
  try {
    names = fs.listFileSync(userDir);
  } catch (e) {
    return '';
  }
  let copied: number = 0;
  let dirs: number = 0;
  for (const name of names) {
    if (!name.endsWith('.userdb')) {
      continue;
    }
    copied += copyDir(`${userDir}/${name}`, `${dst}/${name}`);
    dirs++;
  }
  if (dirs === 0) {
    hilog.info(DOMAIN, TAG, 'no userdb to export');
    return '';
  }
  hilog.info(DOMAIN, TAG, 'exported %{public}d userdb (%{public}d files) -> %{public}s', dirs, copied, dst);
  return dst;
}