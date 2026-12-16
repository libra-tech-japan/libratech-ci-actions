"""tests/slack-notify.test.sh 用の受け口。POST を 1 回だけ受けて 200 を返し、中身をファイルに残す。

使い方: python3 slack-webhook-receiver.py <port を書くファイル> <受けた中身を書くファイル>
受けた中身は 1 行目がパス、2 行目が Content-Type、3 行目以降が本文。
"""
import http.server
import sys


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length)
        with open(sys.argv[2], "wb") as f:
            f.write(self.path.encode() + b"\n")
            f.write(self.headers.get("Content-Type", "").encode() + b"\n")
            f.write(body)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok")

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as f:
    f.write(str(server.server_address[1]))
server.timeout = 30
server.handle_request()
