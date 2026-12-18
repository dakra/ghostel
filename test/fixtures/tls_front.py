"""A TLS server on 127.0.0.1 that passes each connection to a TCP port.

Usage: tls_front.py CERT KEY PORT [cut]

The bytes of a connection go to and from PORT of this host.  Prints the
port it listens on.  With "cut", a connection that PORT ends is closed
without a close notify.  Exits when its standard input ends.
"""

import os
import select
import socket
import ssl
import sys
import threading


def serve(context, conn, port, cut):
    try:
        tls = context.wrap_socket(conn, server_side=True)
    except OSError:
        conn.close()
        return
    upstream = socket.create_connection(("127.0.0.1", port))
    try:
        while True:
            readable, _, _ = select.select([tls, upstream], [], [])
            if tls in readable:
                data = tls.recv(65536)
                while tls.pending():
                    data += tls.recv(65536)
                if not data:
                    return
                upstream.sendall(data)
            if upstream in readable:
                data = upstream.recv(65536)
                if not data:
                    if not cut:
                        tls.unwrap()
                    return
                tls.sendall(data)
    except OSError:
        pass
    finally:
        upstream.close()
        tls.close()


def main():
    cert, key, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
    cut = sys.argv[4:] == ["cut"]
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server = socket.create_server(("127.0.0.1", 0))
    print(server.getsockname()[1], flush=True)
    threading.Thread(
        target=lambda: (sys.stdin.read(), os._exit(0)), daemon=True
    ).start()
    while True:
        conn, _ = server.accept()
        threading.Thread(
            target=serve, args=(context, conn, port, cut), daemon=True
        ).start()


if __name__ == "__main__":
    main()
