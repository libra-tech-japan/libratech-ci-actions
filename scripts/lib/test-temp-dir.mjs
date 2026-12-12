// テスト用一時ディレクトリの作成と後始末。
// makeTempDir で作ったディレクトリは登録され、本モジュールを読んだテストファイルの
// 全テスト終了時（node:test の after）に rmSync で中身ごと消える。
// ESM から import して使う。
import { mkdtempSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { after } from 'node:test';

const registered = new Set();

/**
 * prefix 付きの一時ディレクトリを作って登録する。
 * root 既定は realpath 済みの os.tmpdir()（macOS の /var → /private/var 対策）。
 * @param {string} prefix
 * @param {string} [root]
 * @returns {string} 作成したディレクトリの絶対パス
 */
export function makeTempDir(prefix, root = realpathSync(tmpdir())) {
  const dir = mkdtempSync(path.join(root, prefix));
  registered.add(dir);
  return dir;
}

/** 登録済みディレクトリをすべて削除する（冪等）。 */
export function removeTempDirs() {
  for (const dir of registered) {
    rmSync(dir, { recursive: true, force: true });
    registered.delete(dir);
  }
}

// import 時（＝テスト登録前のトップレベル）に root の after へ登録する。
after(removeTempDirs);
