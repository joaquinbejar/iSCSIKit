"""TCP relay: relay.py HOST PORT LISTEN CUTFILE

While CUTFILE exists nothing moves in either direction and nothing is closed, as
with a pulled cable. When it goes, whatever was held is delivered late.
"""
import asyncio
import os
import sys

host, port, listen, cutfile = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]


async def hold():
    while os.path.exists(cutfile):
        await asyncio.sleep(.02)


async def pump(reader, writer):
    try:
        while True:
            await hold()
            data = await reader.read(65536)
            await hold()
            if not data:
                return
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        pass


async def serve(reader, writer):
    out = None
    try:
        await hold()
        back, out = await asyncio.wait_for(asyncio.open_connection(host, port), 5)
        tasks = [asyncio.create_task(pump(reader, out)), asyncio.create_task(pump(back, writer))]
        await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in tasks:
            task.cancel()
    except (OSError, asyncio.TimeoutError):
        pass
    finally:
        for end in (writer, out):
            if end:
                end.transport.abort()


async def main():
    server = await asyncio.start_server(serve, "localhost", listen)
    async with server:
        await server.serve_forever()

asyncio.run(main())
