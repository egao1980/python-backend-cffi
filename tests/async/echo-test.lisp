(in-package #:python-backend-cffi/async/tests)

;;; A real case: asyncio.start_server echo server whose handler awaits a Lisp
;;; async function, and asyncio.open_connection clients, all driven from Lisp.

(deftest echo-server-driven-from-lisp
  (with-async-test
    (py:py-exec "
async def pbc_echo_handler(reader, writer, transform):
    line = await reader.readline()
    writer.write((await transform(line.decode().strip())).encode() + b'\\n')
    await writer.drain()
    writer.close()
    await writer.wait_closed()
async def pbc_start_echo(transform):
    server = await asyncio.start_server(lambda r, w: pbc_echo_handler(r, w, transform), '127.0.0.1', 0)
    return [server, server.sockets[0].getsockname()[1]]
async def pbc_echo_client(port, message):
    reader, writer = await asyncio.open_connection('127.0.0.1', port)
    writer.write(message.encode() + b'\\n')
    await writer.drain()
    line = await reader.readline()
    writer.close()
    await writer.wait_closed()
    return line.decode().strip()
async def pbc_close_server(server):
    server.close()
    await server.wait_closed()")
    (let* ((transform (pa:py-async-function #'string-upcase :name "transform"))
           (started (let ((py:*convert* nil))
                      (pa:py-await (py:py-call "pbc_start_echo" transform) :timeout 10)))
           (server (py:py-item started 0 :raw t))
           (port (py:py-item started 1)))
      (unwind-protect
           (progn
             (ok (integerp port) (format nil "listening on 127.0.0.1:~A" port))
             (ok (equal (pa:py-await (py:py-call "pbc_echo_client" port "hello") :timeout 10) "HELLO")
                 "one round trip")
             (let* ((messages (loop for i below 20 collect (format nil "msg ~D" i)))
                    (promises (mapcar (lambda (m) (pa:py-promise (py:py-call "pbc_echo_client" port m)))
                                      messages)))
               (ok (equal (mapcar (lambda (p) (evp:wait-promise p :timeout 20)) promises)
                          (mapcar #'string-upcase messages))
                   "20 concurrent clients")))
        (pa:py-await (py:py-call "pbc_close_server" server) :timeout 10)))))
