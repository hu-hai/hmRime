/**
 * 自定义短语（Rime 的 custom_phrase 词典）。
 *
 * 文件放在 user 目录下（`<filesDir>/rime-user/custom_phrase.txt`），
 * 格式沿用 Rime：
 *
 *   文字<Tab>编码[<Tab>权重]
 *
 * 例：
 *   谢谢\tshsh
 *   我的邮箱\tmailbox
 *
 * 为什么用文件而不是设置项：短语是"用户自造词"，数量可变、内容任意，
 * 塞进设置 JSON 会越来越难维护；Rime 自己的做法也是给一个可编辑文本。
 * 改完必须重新部署（librime 在部署期编译词典），所以在设置页保存后会递增
 * deploySeq，由扩展进程执行一次部署。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { prepareUserData } from './EngineData';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Phrases';
const FILE_NAME = 'custom_phrase.txt';

const TEMPLATE = '# 自定义短语：每行一条，格式  文字<Tab>编码[<Tab>权重]\n' +
  '# 例如：\n' +
  '#   谢谢\tshsh\n' +
  '#   我的邮箱\tmailbox\n' +
  '# 改完点「保存并重新部署」生效。\n';

function phrasesPath(context: common.Context): string {
  return `${prepareUserData(context)}/${FILE_NAME}`;
}

/** 读短语文件；不存在时先落一份带说明的模板 */
export function loadPhrases(context: common.Context): string {
  const path: string = phrasesPath(context);
  try {
    return fs.readTextSync(path);
  } catch (e) {
    try {
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, TEMPLATE);
      } finally {
        fs.closeSync(file);
      }
      hilog.info(DOMAIN, TAG, 'created phrase template');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'create phrase file failed: %{public}s', (err as Error).message);
    }
    return TEMPLATE;
  }
}

/** 写短语文件（调用方负责触发重新部署） */
export function savePhrases(context: common.Context, text: string): boolean {
  const path: string = phrasesPath(context);
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, text);
      fs.fsyncSync(file.fd);
    } finally {
      fs.closeSync(file);
    }
    hilog.info(DOMAIN, TAG, 'saved phrases %{public}d bytes', text.length);
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'save phrases failed: %{public}s', (e as Error).message);
    return false;
  }
}

/** 有效行数（去掉空行与注释），用于界面上给一个"存了几条"的反馈 */
export function countPhrases(text: string): number {
  let n: number = 0;
  const lines: string[] = text.split('\n');
  for (const raw of lines) {
    const line: string = raw.replace('\r', '').trim();
    if (line.length === 0 || line.startsWith('#')) {
      continue;
    }
    n++;
  }
  return n;
}