"""Find the first bindable loopback port at or above the requested port."""
import errno
import socket
import sys


def available_port(first):
    for port in range(first, 65536):
        with socket.socket() as listener:
            try:
                listener.bind(('127.0.0.1', port))
                listener.listen()
            except OSError as error:
                if error.errno == errno.EADDRINUSE:
                    continue
                raise
            return port
    raise RuntimeError(f'No available loopback port between {first} and 65535')


if __name__ == '__main__':
    try:
        print(available_port(int(sys.argv[1])))
    except (OSError, RuntimeError, ValueError) as error:
        sys.exit(str(error))
