/**
 * 跨进程部署状态回执。
 *
 * 设置页与输入法扩展是两个沙箱；`deploy_seq` 只能表示“请求已写入”，
 * 不能说明扩展是否已经完成 librime 部署。这里用模块级共享根下的
 * `deploy-status.json` 做一次轻量回执：
 *   - 扩展 runMaintenance 开始时写 running；
 *   - 任务完成/失败后写 done/error；
 *   - 设置页按 deploySeq 轮询，直到读到对应 seq 的终态。
 *
 * 文件很小，且有 atomicWriteText 的 tmp→rename 语义，不需要锁。
 */
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { atomicWriteText, readTextOrEmpty, rimeFilesRoot } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/DeployStatus';

export interface DeployStatus {
  /** 对应 hmrime/deploy_seq；reset/clear 也用各自的 seq 写入 */
  seq: number;
  /** running | done | error */
  state: string;
  message: string;
  updated: number;
}

export function deployStatusPath(context: common.Context): string {
  return `${rimeFilesRoot(context)}/deploy-status.json`;
}

export function readDeployStatus(context: common.Context): DeployStatus | null {
  try {
    const text: string = readTextOrEmpty(deployStatusPath(context));
    if (text.trim().length === 0) {
      return null;
    }
    const parsed: DeployStatus = JSON.parse(text) as DeployStatus;
    if (parsed === null || typeof parsed !== 'object') {
      return null;
    }
    const seq: number = typeof parsed.seq === 'number' ? parsed.seq : Number(parsed.seq);
    if (!Number.isFinite(seq)) {
      return null;
    }
    return {
      seq: seq,
      state: typeof parsed.state === 'string' ? parsed.state : 'error',
      message: typeof parsed.message === 'string' ? parsed.message : '',
      updated: typeof parsed.updated === 'number' ? parsed.updated : 0
    } as DeployStatus;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read deploy status failed: %{public}s', (e as Error).message);
    return null;
  }
}

export function writeDeployStatus(context: common.Context, status: DeployStatus): boolean {
  try {
    const next: DeployStatus = {
      seq: status.seq,
      state: status.state,
      message: status.message,
      updated: status.updated > 0 ? status.updated : Date.now()
    } as DeployStatus;
    const ok: boolean = atomicWriteText(deployStatusPath(context), JSON.stringify(next) + '\n');
    if (!ok) {
      hilog.warn(DOMAIN, TAG, 'write deploy status failed seq=%{public}d state=%{public}s',
        status.seq, status.state);
    }
    return ok;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'write deploy status failed: %{public}s', (e as Error).message);
    return false;
  }
}
