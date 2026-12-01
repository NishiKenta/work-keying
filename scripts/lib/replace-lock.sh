# 成果物の置き換えを1つずつにするロック（scripts/build-app.sh が読み込む）。
#   acquire_replace_lock FILE [待つ秒数]
#
# OS のファイルロック（flock）を、このシェルが開いたファイル記述子（9 番）に掛ける。ロックの持ち主は OS が管理し、
# プロセスが終わると（中断・強制終了でも）OS が外す。そのため、持ち主を書いたファイルも、残ったロックを確かめて
# 取り直す処理も無い（ロックを作ってから持ち主を書くまでの間・残ったロックを消す間、といった隙間が無い）。
# ロック用のファイルは消さない（中身は使わない）。取れなければ 1 を返す。
acquire_replace_lock() {
  local file=$1 seconds=${2:-120}
  exec 9>>"$file" || return 1
  if python3 - "$seconds" <<'PY'
import fcntl
import sys
import time

deadline = time.monotonic() + float(sys.argv[1])
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)  # このシェルと共有しているファイル記述子に掛かる
        sys.exit(0)
    except OSError:
        if time.monotonic() >= deadline:
            sys.exit(1)
        time.sleep(0.1)
PY
  then
    return 0
  fi
  exec 9>&-
  echo "ほかのビルドが置き換え中のため待ちきれませんでした（$file）" >&2
  return 1
}
