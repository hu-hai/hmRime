/**
 * 探针：确认 @kit.UIDesignKit（HDS 组件）在当前 SDK 下可解析。
 * 验证通过后可删除，或留作编译期守护。
 */
import { HdsListItemCard, HdsNavigation, HdsTabs, IconSize, PrefixIcon, SuffixText } from '@kit.UIDesignKit';

export function uidKitProbe(): string {
  // 只做类型引用，避免运行时依赖
  const parts: string[] = [
    typeof HdsListItemCard,
    typeof HdsNavigation,
    typeof HdsTabs,
    typeof IconSize,
    typeof PrefixIcon,
    typeof SuffixText
  ];
  return parts.join(',');
}