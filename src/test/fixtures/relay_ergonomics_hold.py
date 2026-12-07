"""Run a real CLI through a PTY while withholding Enter for the hold case."""
import fcntl
import os
import pty
import select
import sys
import termios
import tty


def main() -> None:
    terminal = sys.stdin.fileno()
    winsize = fcntl.ioctl(terminal, termios.TIOCGWINSZ, bytes(8))
    pid, child = pty.fork()
    if pid == 0:
        fcntl.ioctl(sys.stdin.fileno(), termios.TIOCSWINSZ, winsize)
        os.execv(sys.argv[1], sys.argv[1:])
    saved = termios.tcgetattr(terminal)
    try:
        tty.setraw(terminal)
        while True:
            ready, _, _ = select.select([terminal, child], [], [])
            if child in ready:
                output = os.read(child, 65536)
                if not output:
                    break
                os.write(sys.stdout.fileno(), output)
            if terminal in ready:
                data = os.read(terminal, 65536)
                if not data:
                    break
                data = data.replace(b"\r", b"")
                if data:
                    os.write(child, data)
    finally:
        termios.tcsetattr(terminal, termios.TCSANOW, saved)
        os.close(child)


if __name__ == "__main__":
    main()
