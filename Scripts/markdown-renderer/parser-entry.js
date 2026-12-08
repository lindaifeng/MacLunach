import { minify_sync } from 'terser';
import { parseDocument, stringify } from 'yaml';
export function transform(source, operation, tool = 'javascript') {
  if (tool === 'yamlToJSON') {
    const doc = parseDocument(source, { version: '1.2', intAsBigInt: true, uniqueKeys: true, stringKeys: true });
    if (doc.errors.length) throw doc.errors[0];
    const value = doc.toJS({ maxAliasCount: 100 });
    let budget = 10 * 1024 * 1024;
    return JSON.stringify(value, (key, item) => {
      budget -= key.length * 3 + (typeof item === 'string' ? item.length * 3 : 32);
      if (budget < 0) throw new Error('展开后的 JSON 过大，请缩小输入或减少别名');
      if (typeof item === 'bigint') {
        if (item > BigInt(Number.MAX_SAFE_INTEGER) || item < BigInt(Number.MIN_SAFE_INTEGER)) {
          throw new Error('整数超出 JSON 安全转换范围，请保留原文或将其写为字符串');
        }
        return Number(item);
      }
      if (typeof item === 'number' && !Number.isFinite(item)) throw new Error('JSON 不支持无穷大或 NaN');
      return item;
    }, 2);
  }
  if (tool === 'jsonToYAML') {
    // 先以 YAML 的 JSON 子集读取整数，避免 JSON.parse 提前丢失精度。
    const doc = parseDocument(source, { schema: 'json', intAsBigInt: true, uniqueKeys: true });
    if (doc.errors.length) throw doc.errors[0];
    return stringify(doc.toJS({ maxAliasCount: 100 }));
  }
  try {
    return minify_sync(source, { compress: false, mangle: false,
      format: { beautify: operation === 'format', comments: false } }).code;
  } catch (error) {
    throw new Error(`${error.message}（第 ${error.line ?? '?'} 行，第 ${error.col ?? '?'} 列）`);
  }
}
