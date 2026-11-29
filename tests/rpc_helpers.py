import json
import queue
import threading


def start_line_reader(stream):
    lines = queue.Queue()

    def read():
        while True:
            line = stream.readline()
            lines.put(line)
            if not line:
                break

    threading.Thread(target=read, daemon=True).start()
    return lines


def send_rpc_message(process, message):
    process.stdin.write((json.dumps(message) + "\n").encode("utf-8"))
    process.stdin.flush()
