"""g3-harness.sh's stand-in for research-broker's admin socket: serves
GET /admin/health on the unix socket argv[1], answering with the status
line argv[2] and the body argv[3], until killed.
"""
import socket
import sys

path, status, body = sys.argv[1], sys.argv[2], sys.argv[3].encode()
srv = socket.socket(socket.AF_UNIX)
srv.bind(path)
srv.listen()
while True:
    conn, _ = srv.accept()
    with conn:
        conn.recv(65536)
        conn.sendall(f"HTTP/1.0 {status}\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body)
