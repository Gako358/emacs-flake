{ python3Packages, makeWrapper, writeTextFile }:
let
  python = python3Packages.python.withPackages (ps: [ ps.mcp ]);
  serverSource = writeTextFile {
    name = "docker-mcp-source";
    destination = "/server.py";
    text = ''
    #!/usr/bin/env python3
    import asyncio
    import json
    import os
    import re
    import signal
    import sys
    import time
    import urllib.parse

    from mcp.server.lowlevel import Server
    from mcp.server.stdio import stdio_server
    from mcp.types import CallToolResult, ListToolsResult, TextContent, Tool


    class HttpError(Exception):
        def __init__(self, status, message, docker_style=False, close=False):
            super().__init__(message)
            self.status = status
            self.message = message
            self.docker_style = docker_style
            self.close = close


    class UpstreamUnavailable(HttpError):
        def __init__(self):
            super().__init__(502, "upstream unavailable", False)


    LABEL_KEY_RE = re.compile(r"^[a-z0-9][a-z0-9.-]{0,63}$")
    SESSION_LABEL_VALUE_RE = re.compile(r"^[0-9a-f]{16}\.[0-9]{1,10}\.[0-9a-f]{16}$")
    CONFIG_PATH_RE = re.compile(r"^/[A-Za-z0-9/._-]+$")
    CONFIG_KEYS = {"schemaVersion", "role", "labelKey", "labelValue", "upstream", "listen", "socketMode", "allowHostNetwork"}

    ID_RE_STR = r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}"
    ID_RE = re.compile(r"^" + ID_RE_STR + r"$")
    IMG_RE = re.compile(r"^(?=.{1,512}$)([A-Za-z0-9][A-Za-z0-9._-]*(:[0-9]{1,5})?(/[A-Za-z0-9][A-Za-z0-9._-]*)*(:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?(@sha256:[0-9a-f]{64})?|sha256:[0-9a-f]{64})$")
    PORT_KEY_RE = re.compile(r"^[0-9]{1,5}(/(tcp|udp|sctp))?$")
    TMPFS_VALUE_RE = re.compile(r"^[A-Za-z0-9=,._-]*$")
    EXTRA_HOSTS_RE = re.compile(r"^[A-Za-z0-9.-]+:([0-9A-Fa-f:.]+|host-gateway)$")
    SECURITY_OPT_RE = re.compile(r"^no-new-privileges(:.*)?$")
    VERSION_PREFIX_RE = re.compile(r"^/v1\.[0-9]{1,3}")
    CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")
    CHUNK_SIZE_RE = re.compile(rb"^[0-9A-Fa-f]{1,8}$")

    HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer", "transfer-encoding", "upgrade"}

    CONTAINER_TOP = {
        "Hostname", "Domainname", "User", "AttachStdin", "AttachStdout", "AttachStderr", "ExposedPorts", "Tty",
        "OpenStdin", "StdinOnce", "Env", "Cmd", "Healthcheck", "ArgsEscaped", "Image", "Volumes", "WorkingDir",
        "Entrypoint", "NetworkDisabled", "MacAddress", "OnBuild", "Labels", "StopSignal", "StopTimeout", "Shell",
        "HostConfig", "NetworkingConfig",
    }
    HOST_CONFIG_PASSTHROUGH = {
        "CapDrop", "Dns", "DnsOptions", "DnsSearch", "AutoRemove", "Init", "ReadonlyRootfs", "Ulimits", "GroupAdd",
        "ConsoleSize", "Memory", "MemoryReservation", "MemorySwap", "MemorySwappiness", "NanoCpus", "CpuShares",
        "CpuPeriod", "CpuQuota", "CpusetCpus", "CpusetMems", "BlkioWeight", "PidsLimit", "ShmSize", "OomScoreAdj",
    }
    HOST_CONFIG_SPECIAL = {
        "Binds", "Mounts", "Tmpfs", "PortBindings", "PublishAllPorts", "NetworkMode", "ExtraHosts", "RestartPolicy",
        "SecurityOpt", "IpcMode", "CgroupnsMode", "LogConfig",
    }
    HOST_CONFIG_DELETE = {"MaskedPaths", "ReadonlyPaths"}
    # Keys outside this set (Privileged, OomKillDisable, CapAdd, PidMode, Devices, ...) are rejected by
    # check_unknown whenever non-empty: that is the "must be false/empty" rule for those keys.
    HOST_CONFIG_ALLOWED = HOST_CONFIG_PASSTHROUGH | HOST_CONFIG_SPECIAL | HOST_CONFIG_DELETE
    EXEC_ALLOWED = {"AttachStdin", "AttachStdout", "AttachStderr", "DetachKeys", "Tty", "ConsoleSize", "Env", "Cmd", "WorkingDir", "User"}
    NETWORK_ALLOWED = {"Name", "CheckDuplicate", "Driver", "Internal", "Attachable", "EnableIPv4", "EnableIPv6", "IPAM", "Labels"}
    CONNECT_ALLOWED = {"Container", "EndpointConfig", "Force"}
    VOLUME_ALLOWED = {"Name", "Driver", "Labels"}
    NETWORKINGCONFIG_ALLOWED = {"EndpointsConfig"}
    ENDPOINT_ALLOWED = {"Aliases", "DNSNames", "NetworkID", "MacAddress", "GwPriority"}

    HEAD_LIMIT = 65536
    MAX_HEADERS = 100
    IDLE_TIMEOUT = 60
    JSON_LIMIT = 1024 * 1024
    LIST_LIMIT = 16 * 1024 * 1024
    RESOLVE_LIMIT = 4 * 1024 * 1024
    LOG_STREAM_LIMIT = 256 * 1024


    def is_empty(value):
        if isinstance(value, dict):
            return all(is_empty(v) for v in value.values())
        if isinstance(value, list):
            return len(value) == 0
        return value is None or value is False or value == 0 or value == ""


    def check_unknown(obj, allowed, path):
        for key, value in obj.items():
            if key not in allowed and not is_empty(value):
                return f"{path}{key} is not allowed"
        return None


    def inject_label_filter(query, label_key, label_value):
        raw = query.get("filters")
        filters = {}
        if raw:
            try:
                parsed = json.loads(raw)
                if isinstance(parsed, dict):
                    filters = parsed
            except ValueError:
                filters = {}
        # Real dockerd rejects a filters object whose keys mix the legacy map-of-bool form with
        # the list form (one "invalid filter" error for the whole request), so every key is
        # normalised to list form before our own label filter is added.
        normalized = {}
        for key, value in filters.items():
            if isinstance(value, dict):
                normalized[key] = [k for k, enabled in value.items() if enabled]
            elif isinstance(value, list):
                normalized[key] = list(value)
        normalized.setdefault("label", [])
        normalized["label"].append(f"{label_key}={label_value}")
        query["filters"] = json.dumps(normalized, separators=(",", ":"))


    def demux_logs(raw, tty):
        if tty:
            return {"stdout": raw[:LOG_STREAM_LIMIT].decode("utf-8", "replace"), "stderr": ""}
        stdout = bytearray()
        stderr = bytearray()
        i = 0
        while i + 8 <= len(raw):
            stream_type = raw[i]
            size = int.from_bytes(raw[i + 4:i + 8], "big")
            i += 8
            chunk = raw[i:i + size]
            i += size
            target = stdout if stream_type == 1 else stderr
            if len(target) < LOG_STREAM_LIMIT:
                target.extend(chunk[:LOG_STREAM_LIMIT - len(target)])
        return {"stdout": bytes(stdout).decode("utf-8", "replace"), "stderr": bytes(stderr).decode("utf-8", "replace")}


    def split_target(target):
        if "?" in target:
            path, _, query = target.partition("?")
        else:
            path, query = target, ""
        return path, query


    def normalize_path(raw_path):
        if CONTROL_RE.search(raw_path):
            raise HttpError(400, "invalid path")
        try:
            decoded = urllib.parse.unquote(raw_path, encoding="utf-8", errors="strict")
        except UnicodeDecodeError as exc:
            raise HttpError(400, "invalid path") from exc
        if CONTROL_RE.search(decoded):
            raise HttpError(400, "invalid path")
        match = VERSION_PREFIX_RE.match(decoded)
        if match:
            decoded = decoded[match.end():]
        if not decoded.startswith("/"):
            raise HttpError(400, "invalid path")
        segments = decoded.split("/")
        if ".." in segments or "" in segments[1:-1]:
            raise HttpError(400, "invalid path")
        return decoded


    def parse_query(raw_query):
        pairs = urllib.parse.parse_qsl(raw_query, keep_blank_values=True, encoding="utf-8", errors="strict")
        return dict(pairs)


    def encode_query(query):
        return urllib.parse.urlencode(query)


    async def read_request_line_and_headers(reader):
        try:
            raw = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), IDLE_TIMEOUT)
        except asyncio.IncompleteReadError:
            return None
        except asyncio.LimitOverrunError as exc:
            raise HttpError(400, "request head too large") from exc
        except asyncio.TimeoutError:
            return None
        if len(raw) > HEAD_LIMIT:
            raise HttpError(400, "request head too large")
        head = raw[:-4]
        lines = head.split(b"\r\n")
        if not lines or not lines[0]:
            raise HttpError(400, "invalid request")
        try:
            request_line = lines[0].decode("ascii")
        except UnicodeDecodeError as exc:
            raise HttpError(400, "invalid request") from exc
        # Clients may send un-encoded spaces inside query values (e.g. raw JSON filters);
        # tolerate that by anchoring on the method (first token) and version (last token).
        parts = request_line.split(" ")
        if len(parts) < 3 or parts[-1] not in ("HTTP/1.0", "HTTP/1.1"):
            raise HttpError(400, "invalid request")
        method, target = parts[0], " ".join(parts[1:-1])
        header_lines = [line for line in lines[1:] if line]
        if len(header_lines) > MAX_HEADERS:
            raise HttpError(400, "too many headers")
        headers = []
        for line in header_lines:
            try:
                text = line.decode("latin1")
            except UnicodeDecodeError as exc:
                raise HttpError(400, "invalid request") from exc
            if ":" not in text:
                raise HttpError(400, "invalid request")
            name, _, value = text.partition(":")
            headers.append((name.strip(), value.strip()))
        return method, target, headers


    async def read_response_head(reader):
        try:
            raw = await reader.readuntil(b"\r\n\r\n")
        except asyncio.IncompleteReadError as exc:
            raise HttpError(502, "upstream closed early") from exc
        except asyncio.LimitOverrunError as exc:
            raise HttpError(502, "upstream response head too large") from exc
        head = raw[:-4]
        lines = head.split(b"\r\n")
        try:
            status_line = lines[0].decode("latin1")
            status = int(status_line.split(" ", 2)[1])
            headers = []
            for line in lines[1:]:
                if not line:
                    continue
                text = line.decode("latin1")
                name, _, value = text.partition(":")
                headers.append((name.strip(), value.strip()))
        except (IndexError, ValueError) as exc:
            raise HttpError(502, "malformed upstream response head") from exc
        return status, headers


    async def copy_exact(reader, writer, n):
        remaining = n
        while remaining > 0:
            chunk = await reader.read(min(65536, remaining))
            if not chunk:
                raise HttpError(502, "upstream closed early")
            writer.write(chunk)
            await writer.drain()
            remaining -= len(chunk)


    async def copy_chunked(reader, writer, bad_status=502):
        # Both call sites copy a chunked body after the other side's head may already be in
        # flight (request-copy forces close via `streamed`; response-copy has already sent the
        # client's response head), so every error here must close rather than attempt a second
        # response.
        closed_message = "upstream closed early" if bad_status == 502 else "request body closed early"
        while True:
            try:
                line = await reader.readline()
            except (asyncio.LimitOverrunError, ValueError) as exc:
                raise HttpError(bad_status, "malformed chunked encoding", close=True) from exc
            if not line:
                raise HttpError(bad_status, closed_message, close=True)
            size_field = line.split(b";", 1)[0].strip()
            if not CHUNK_SIZE_RE.fullmatch(size_field):
                raise HttpError(bad_status, "malformed chunked encoding", close=True)
            writer.write(line)
            size = int(size_field, 16)
            if size == 0:
                while True:
                    try:
                        trailer = await reader.readline()
                    except (asyncio.LimitOverrunError, ValueError) as exc:
                        raise HttpError(bad_status, "malformed chunked encoding", close=True) from exc
                    writer.write(trailer)
                    if trailer in (b"\r\n", b""):
                        break
                await writer.drain()
                return
            try:
                data = await reader.readexactly(size)
                crlf = await reader.readexactly(2)
            except asyncio.IncompleteReadError as exc:
                raise HttpError(bad_status, closed_message, close=True) from exc
            writer.write(data)
            writer.write(crlf)
            await writer.drain()


    async def read_bounded_body(reader, content_length, chunked, limit):
        # Always talks to upstream, never the client; none of these raises happen after a
        # response head has gone to the client, so the connection can stay keep-alive.
        if content_length is not None:
            try:
                n = int(content_length)
            except ValueError as exc:
                raise HttpError(502, "invalid content-length") from exc
            if n < 0 or n > limit:
                raise HttpError(502, "response too large")
            try:
                return await reader.readexactly(n)
            except asyncio.IncompleteReadError as exc:
                raise HttpError(502, "upstream closed early") from exc
        if chunked:
            buf = bytearray()
            while True:
                try:
                    line = await reader.readline()
                except (asyncio.LimitOverrunError, ValueError) as exc:
                    raise HttpError(502, "malformed chunked encoding") from exc
                if not line:
                    raise HttpError(502, "upstream closed early")
                size_field = line.split(b";", 1)[0].strip()
                if not CHUNK_SIZE_RE.fullmatch(size_field):
                    raise HttpError(502, "malformed chunked encoding")
                size = int(size_field, 16)
                if size == 0:
                    while True:
                        try:
                            trailer = await reader.readline()
                        except (asyncio.LimitOverrunError, ValueError) as exc:
                            raise HttpError(502, "malformed chunked encoding") from exc
                        if trailer in (b"\r\n", b""):
                            break
                    break
                if len(buf) + size > limit:
                    raise HttpError(502, "response too large")
                try:
                    buf += await reader.readexactly(size)
                    await reader.readexactly(2)
                except asyncio.IncompleteReadError as exc:
                    raise HttpError(502, "upstream closed early") from exc
            return bytes(buf)
        return b""


    async def read_bounded_body_from_client(reader, header_map, limit):
        length = header_map.get("content-length")
        if length is not None:
            try:
                n = int(length)
            except ValueError as exc:
                raise HttpError(400, "invalid content-length", close=True) from exc
            if n < 0:
                raise HttpError(400, "invalid content-length", close=True)
            if n > limit:
                raise HttpError(413, "request body too large")
            try:
                return await reader.readexactly(n)
            except asyncio.IncompleteReadError as exc:
                raise HttpError(400, "request body closed early", close=True) from exc
        if header_map.get("transfer-encoding") is not None:
            buf = bytearray()
            while True:
                try:
                    line = await reader.readline()
                except (asyncio.LimitOverrunError, ValueError) as exc:
                    raise HttpError(400, "malformed chunked encoding", close=True) from exc
                if not line:
                    raise HttpError(400, "malformed chunked encoding", close=True)
                size_field = line.split(b";", 1)[0].strip()
                if not CHUNK_SIZE_RE.fullmatch(size_field):
                    raise HttpError(400, "malformed chunked encoding", close=True)
                size = int(size_field, 16)
                if size == 0:
                    while True:
                        try:
                            trailer = await reader.readline()
                        except (asyncio.LimitOverrunError, ValueError) as exc:
                            raise HttpError(400, "malformed chunked encoding", close=True) from exc
                        if trailer in (b"\r\n", b""):
                            break
                    break
                if len(buf) + size > limit:
                    raise HttpError(413, "request body too large")
                try:
                    buf += await reader.readexactly(size)
                    await reader.readexactly(2)
                except asyncio.IncompleteReadError as exc:
                    raise HttpError(400, "malformed chunked encoding", close=True) from exc
            return bytes(buf)
        return b""


    def parse_json_body(raw):
        if not raw:
            return {}
        try:
            return json.loads(raw)
        except ValueError as exc:
            raise HttpError(400, "invalid JSON body") from exc


    def write_head_only(writer, status, headers):
        reason = {
            100: "Continue", 101: "Switching Protocols", 200: "OK", 204: "No Content", 400: "Bad Request",
            403: "Forbidden", 404: "Not Found", 409: "Conflict", 413: "Payload Too Large", 500: "Internal Server Error",
            502: "Bad Gateway",
        }.get(status, "OK")
        text = f"HTTP/1.1 {status} {reason}\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers) + "\r\n"
        writer.write(text.encode("latin1"))


    async def write_error(writer, status, message, docker_style=False, close=True):
        text = message if docker_style else f"eca-jail docker proxy: {message}"
        body = json.dumps({"message": text}).encode("utf-8")
        headers = [("Content-Type", "application/json"), ("Content-Length", str(len(body)))]
        if close:
            headers.append(("Connection", "close"))
        write_head_only(writer, status, headers)
        writer.write(body)
        await writer.drain()


    async def splice(a_reader, a_writer, b_reader, b_writer):
        async def pump(r, w):
            try:
                while True:
                    data = await r.read(65536)
                    if not data:
                        break
                    w.write(data)
                    await w.drain()
            except (ConnectionError, OSError):
                pass
            finally:
                try:
                    w.write_eof()
                except (AttributeError, OSError, RuntimeError, NotImplementedError):
                    pass
        await asyncio.gather(pump(a_reader, b_writer), pump(b_reader, a_writer), return_exceptions=True)


    def filtered_request_headers(headers):
        return [(k, v) for k, v in headers if k.lower() not in HOP_BY_HOP and k.lower() not in ("expect", "content-length", "host")]


    async def forward_request(app, method, upath, client_headers, body_mode, filter_fn, client_reader, client_writer, client_wants_upgrade):
        try:
            ureader, uwriter = await asyncio.open_unix_connection(app.upstream, limit=1 << 20)
        except OSError as exc:
            raise UpstreamUnavailable() from exc
        try:
            send_headers = filtered_request_headers(client_headers)
            send_headers.append(("Host", "docker"))
            if isinstance(body_mode, bytes):
                send_headers.append(("Content-Length", str(len(body_mode))))
            elif isinstance(body_mode, tuple):
                _, length, chunked = body_mode
                if chunked:
                    send_headers.append(("Transfer-Encoding", "chunked"))
                elif length is not None:
                    send_headers.append(("Content-Length", str(length)))
            if client_wants_upgrade:
                send_headers.append(("Connection", "Upgrade"))
                send_headers.append(("Upgrade", "tcp"))
            else:
                send_headers.append(("Connection", "close"))
            head = (f"{method} {upath} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in send_headers) + "\r\n").encode("latin1")
            uwriter.write(head)
            if isinstance(body_mode, bytes):
                uwriter.write(body_mode)
            elif isinstance(body_mode, tuple):
                _, length, chunked = body_mode
                if chunked:
                    await copy_chunked(client_reader, uwriter, 400)
                elif length:
                    await copy_exact(client_reader, uwriter, length)
            await uwriter.drain()
            status, resp_headers = await read_response_head(ureader)
            resp_map = {k.lower(): v for k, v in resp_headers}
            content_length = resp_map.get("content-length")
            is_chunked = "chunked" in resp_map.get("transfer-encoding", "").lower()
            # Hijacked attach/exec streams reply 101, or 2xx with neither framing header: raw bytes follow.
            hijack = status == 101 or (200 <= status < 300 and content_length is None and not is_chunked)
            out_headers = [(k, v) for k, v in resp_headers if k.lower() not in HOP_BY_HOP]
            if hijack:
                if status == 101:
                    out_headers = resp_headers
                reason = "Switching Protocols" if status == 101 else "OK"
                client_writer.write((f"HTTP/1.1 {status} {reason}\r\n" + "".join(f"{k}: {v}\r\n" for k, v in out_headers) + "\r\n").encode("latin1"))
                await client_writer.drain()
                await splice(ureader, uwriter, client_reader, client_writer)
                return True
            if method == "HEAD":
                write_head_only(client_writer, status, out_headers)
                await client_writer.drain()
                return False
            if filter_fn is not None:
                raw_body = await read_bounded_body(ureader, content_length, is_chunked, LIST_LIMIT)
                new_body = filter_fn(raw_body)
                out_headers = [(k, v) for k, v in out_headers if k.lower() != "content-length"] + [("Content-Length", str(len(new_body)))]
                write_head_only(client_writer, status, out_headers)
                client_writer.write(new_body)
                await client_writer.drain()
                return False
            if content_length is not None:
                try:
                    parsed_length = int(content_length)
                except ValueError as exc:
                    raise HttpError(502, "invalid content-length") from exc
                if parsed_length < 0:
                    raise HttpError(502, "invalid content-length")
                write_head_only(client_writer, status, out_headers)
                try:
                    await copy_exact(ureader, client_writer, parsed_length)
                except HttpError:
                    return True
                await client_writer.drain()
                return False
            if is_chunked:
                write_head_only(client_writer, status, out_headers + [("Transfer-Encoding", "chunked")])
                try:
                    await copy_chunked(ureader, client_writer)
                except HttpError:
                    return True
                return False
            out_headers = out_headers + [("Connection", "close")]
            write_head_only(client_writer, status, out_headers)
            await client_writer.drain()
            return True
        finally:
            if not uwriter.is_closing():
                uwriter.close()


    class ProxyPolicy:
        def __init__(self, config):
            self.label_key = config["labelKey"]
            self.label_value = config["labelValue"]
            self.upstream = config["upstream"]
            self.allow_host_network = config["allowHostNetwork"]

        async def upstream_simple(self, method, path):
            try:
                reader, writer = await asyncio.open_unix_connection(self.upstream, limit=1 << 20)
            except OSError as exc:
                raise UpstreamUnavailable() from exc
            try:
                writer.write(f"{method} {path} HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\r\n".encode("latin1"))
                await writer.drain()
                status, headers = await read_response_head(reader)
                resp_map = {k.lower(): v for k, v in headers}
                body = await read_bounded_body(reader, resp_map.get("content-length"), "chunked" in resp_map.get("transfer-encoding", "").lower(), RESOLVE_LIMIT)
                return status, headers, body
            except (OSError, ConnectionError) as exc:
                raise UpstreamUnavailable() from exc
            finally:
                writer.close()

        async def resolve(self, kind, raw_id):
            safe = ""
            path = {
                "container": f"/containers/{urllib.parse.quote(raw_id, safe=safe)}/json",
                "network": f"/networks/{urllib.parse.quote(raw_id, safe=safe)}",
                "volume": f"/volumes/{urllib.parse.quote(raw_id, safe=safe)}",
                "exec": f"/exec/{urllib.parse.quote(raw_id, safe=safe)}/json",
            }[kind]
            status, _, body = await self.upstream_simple("GET", path)
            if status == 404:
                return None, None, "not_found"
            if status != 200:
                return None, None, "upstream_error"
            try:
                data = json.loads(body)
            except ValueError:
                return None, None, "upstream_error"
            if kind == "exec":
                container_id = data.get("ContainerID")
                if not container_id:
                    return None, None, "upstream_error"
                _, labels, err = await self.resolve("container", container_id)
                if err:
                    return None, None, err
                return data.get("ID", raw_id), labels, None
            if kind == "volume":
                return data.get("Name", raw_id), data.get("Labels") or {}, None
            if kind == "container":
                # Real dockerd keeps container labels under Config.Labels only; some fixtures put
                # them at the top level too, so accept either.
                labels = data.get("Labels") or (data.get("Config") or {}).get("Labels") or {}
                return data.get("Id", raw_id), labels, None
            return data.get("Id", raw_id), data.get("Labels") or {}, None

        async def check_owned(self, kind, raw_id):
            full_id, labels, err = await self.resolve(kind, raw_id)
            if err:
                return None, err
            if labels.get(self.label_key) != self.label_value:
                return None, "not_found"
            return full_id, None

        async def owned(self, kind, raw_id):
            full_id, err = await self.check_owned(kind, raw_id)
            return full_id is not None

        def list_filter(self, shape):
            label_key, label_value = self.label_key, self.label_value

            def filt(raw):
                try:
                    data = json.loads(raw) if raw else ([] if shape != "volumes" else {})
                except ValueError:
                    return raw
                if shape == "volumes":
                    if not isinstance(data, dict):
                        return raw
                    items = [i for i in (data.get("Volumes") or []) if isinstance(i, dict) and (i.get("Labels") or {}).get(label_key) == label_value]
                    data["Volumes"] = items
                    result = data
                else:
                    if not isinstance(data, list):
                        return raw
                    result = [i for i in data if isinstance(i, dict) and (i.get("Labels") or {}).get(label_key) == label_value]
                return json.dumps(result, separators=(",", ":")).encode("utf-8")

            return filt

        async def validate_container_create(self, body):
            if not isinstance(body, dict):
                raise HttpError(400, "invalid JSON body")
            err = check_unknown(body, CONTAINER_TOP, "")
            if err:
                raise HttpError(403, err)
            image = body.get("Image")
            if not isinstance(image, str) or not image:
                raise HttpError(403, "Image is required")
            exposed_ports = body.get("ExposedPorts") or {}
            host_network = False
            hc = body.get("HostConfig")
            if hc is not None:
                if not isinstance(hc, dict):
                    raise HttpError(400, "invalid JSON body")
                host_network = await self.validate_host_config(hc, exposed_ports)
                body["HostConfig"] = hc
            nc = body.get("NetworkingConfig")
            if nc is not None:
                if not isinstance(nc, dict):
                    raise HttpError(400, "invalid JSON body")
                if host_network and not is_empty(nc):
                    raise HttpError(403, "NetworkingConfig is not allowed")
                await self.validate_networking_config(nc)
            labels = dict(body.get("Labels") or {})
            labels[self.label_key] = self.label_value
            body["Labels"] = labels
            return json.dumps(body, separators=(",", ":")).encode("utf-8")

        async def validate_host_config(self, hc, exposed_ports):
            err = check_unknown(hc, HOST_CONFIG_ALLOWED, "HostConfig.")
            if err:
                raise HttpError(403, err)
            for key in HOST_CONFIG_DELETE:
                hc.pop(key, None)
            if not is_empty(hc.get("Binds")):
                for entry in hc["Binds"]:
                    if not isinstance(entry, str):
                        raise HttpError(400, "invalid JSON body")
                    parts = entry.split(":")
                    if len(parts) not in (2, 3):
                        raise HttpError(403, "HostConfig.Binds is not allowed")
                    source, dest = parts[0], parts[1]
                    if source.startswith(("/", ".", "~")):
                        raise HttpError(403, "host bind mounts are not allowed")
                    if not dest.startswith("/") or not await self.owned("volume", source):
                        raise HttpError(403, "HostConfig.Binds is not allowed")
            if not is_empty(hc.get("Mounts")):
                for mount in hc["Mounts"]:
                    if not isinstance(mount, dict):
                        raise HttpError(400, "invalid JSON body")
                    mtype = mount.get("Type")
                    if mtype == "volume":
                        source = mount.get("Source")
                        if not isinstance(source, str) or not await self.owned("volume", source):
                            raise HttpError(403, "HostConfig.Mounts is not allowed")
                        verr = check_unknown(mount.get("VolumeOptions") or {}, {"NoCopy", "Labels", "Subpath"}, "HostConfig.Mounts.VolumeOptions.")
                        if verr:
                            raise HttpError(403, verr)
                    elif mtype == "tmpfs":
                        terr = check_unknown(mount.get("TmpfsOptions") or {}, {"SizeBytes", "Mode"}, "HostConfig.Mounts.TmpfsOptions.")
                        if terr:
                            raise HttpError(403, terr)
                    else:
                        raise HttpError(403, "HostConfig.Mounts is not allowed")
            if not is_empty(hc.get("Tmpfs")):
                for value in hc["Tmpfs"].values():
                    if not isinstance(value, str) or not TMPFS_VALUE_RE.fullmatch(value):
                        raise HttpError(403, "HostConfig.Tmpfs is not allowed")
            port_bindings = hc.get("PortBindings") or {}
            if not is_empty(port_bindings):
                for key, bindings in port_bindings.items():
                    if not PORT_KEY_RE.fullmatch(key) or not isinstance(bindings, list):
                        raise HttpError(403, "HostConfig.PortBindings is not allowed")
                    if not 1 <= int(key.split("/", 1)[0]) <= 65535:
                        raise HttpError(403, "HostConfig.PortBindings is not allowed")
                    for binding in bindings:
                        if not isinstance(binding, dict):
                            raise HttpError(400, "invalid JSON body")
                        host_ip = binding.get("HostIp") or ""
                        if host_ip not in ("", "127.0.0.1", "::1"):
                            raise HttpError(403, "HostConfig.PortBindings is not allowed")
                        if host_ip == "":
                            binding["HostIp"] = "127.0.0.1"
                        host_port = binding.get("HostPort") or ""
                        if host_port != "" and not (isinstance(host_port, str) and host_port.isdigit() and 1024 <= int(host_port) <= 65535):
                            raise HttpError(403, "HostConfig.PortBindings is not allowed")
                hc["PortBindings"] = port_bindings
            if hc.get("PublishAllPorts") is True:
                bindings = hc.get("PortBindings") or {}
                for key in exposed_ports:
                    bindings.setdefault(key, [{"HostIp": "127.0.0.1", "HostPort": ""}])
                hc["PortBindings"] = bindings
                hc["PublishAllPorts"] = False
            network_mode = hc.get("NetworkMode") or ""
            host_network = False
            if network_mode in ("", "default", "bridge", "none"):
                pass
            elif network_mode == "host":
                if not self.allow_host_network:
                    raise HttpError(403, "network mode host is not allowed")
                if not is_empty(hc.get("PortBindings")):
                    raise HttpError(403, "network mode host is not allowed")
                hc["PublishAllPorts"] = False
                host_network = True
                drop = set(hc.get("CapDrop") or []) | {"NET_RAW", "NET_ADMIN", "NET_BIND_SERVICE"}
                hc["CapDrop"] = sorted(drop)
            elif network_mode.startswith("container:") or not await self.owned("network", network_mode):
                raise HttpError(403, "HostConfig.NetworkMode is not allowed")
            if not is_empty(hc.get("ExtraHosts")):
                for entry in hc["ExtraHosts"]:
                    if not isinstance(entry, str) or not EXTRA_HOSTS_RE.fullmatch(entry):
                        raise HttpError(403, "HostConfig.ExtraHosts is not allowed")
            restart = hc.get("RestartPolicy") or {}
            if (restart.get("Name") or "") not in ("", "no"):
                raise HttpError(403, "HostConfig.RestartPolicy is not allowed")
            if not is_empty(hc.get("SecurityOpt")):
                for entry in hc["SecurityOpt"]:
                    if not isinstance(entry, str) or not SECURITY_OPT_RE.fullmatch(entry):
                        raise HttpError(403, "HostConfig.SecurityOpt is not allowed")
            if (hc.get("IpcMode") or "") not in ("", "private", "shareable", "none"):
                raise HttpError(403, "HostConfig.IpcMode is not allowed")
            if (hc.get("CgroupnsMode") or "") not in ("", "private"):
                raise HttpError(403, "HostConfig.CgroupnsMode is not allowed")
            log_config = hc.get("LogConfig") or {}
            if (log_config.get("Type") or "") not in ("", "json-file", "local"):
                raise HttpError(403, "HostConfig.LogConfig is not allowed")
            lerr = check_unknown(log_config.get("Config") or {}, {"max-size", "max-file"}, "HostConfig.LogConfig.Config.")
            if lerr:
                raise HttpError(403, lerr)
            return host_network

        async def validate_networking_config(self, nc):
            err = check_unknown(nc, NETWORKINGCONFIG_ALLOWED, "NetworkingConfig.")
            if err:
                raise HttpError(403, err)
            endpoints = nc.get("EndpointsConfig") or {}
            for name, ep in endpoints.items():
                if not isinstance(ep, dict):
                    raise HttpError(400, "invalid JSON body")
                if name not in ("bridge", "default") and not await self.owned("network", name):
                    raise HttpError(403, "NetworkingConfig is not allowed")
                eerr = check_unknown(ep, ENDPOINT_ALLOWED, f"NetworkingConfig.EndpointsConfig.{name}.")
                if eerr:
                    raise HttpError(403, eerr)
                network_id = ep.get("NetworkID")
                if network_id and network_id != name:
                    raise HttpError(403, f"NetworkingConfig.EndpointsConfig.{name}.NetworkID is not allowed")

        def validate_exec_create(self, body):
            if not isinstance(body, dict):
                raise HttpError(400, "invalid JSON body")
            err = check_unknown(body, EXEC_ALLOWED, "")
            if err:
                raise HttpError(403, err)
            cmd = body.get("Cmd")
            if not isinstance(cmd, list) or not cmd:
                raise HttpError(403, "Cmd is required")
            return json.dumps(body, separators=(",", ":")).encode("utf-8")

        def validate_network_create(self, body):
            if not isinstance(body, dict):
                raise HttpError(400, "invalid JSON body")
            err = check_unknown(body, NETWORK_ALLOWED, "")
            if err:
                raise HttpError(403, err)
            name = body.get("Name")
            if not isinstance(name, str) or not name:
                raise HttpError(403, "Name is required")
            if body.get("Driver", "") not in ("", "bridge"):
                raise HttpError(403, "Driver is not allowed")
            ipam = body.get("IPAM")
            if ipam is not None and not is_empty(ipam):
                if not isinstance(ipam, dict):
                    raise HttpError(400, "invalid JSON body")
                ierr = check_unknown(ipam, {"Driver", "Config"}, "IPAM.")
                if ierr:
                    raise HttpError(403, ierr)
                if ipam.get("Driver", "") not in ("", "default"):
                    raise HttpError(403, "IPAM.Driver is not allowed")
                for entry in ipam.get("Config") or []:
                    if not isinstance(entry, dict):
                        raise HttpError(400, "invalid JSON body")
                    cerr = check_unknown(entry, {"Subnet", "IPRange", "Gateway"}, "IPAM.Config.")
                    if cerr:
                        raise HttpError(403, cerr)
            labels = dict(body.get("Labels") or {})
            labels[self.label_key] = self.label_value
            body["Labels"] = labels
            return json.dumps(body, separators=(",", ":")).encode("utf-8")

        async def validate_connect(self, body):
            if not isinstance(body, dict):
                raise HttpError(400, "invalid JSON body")
            err = check_unknown(body, CONNECT_ALLOWED, "")
            if err:
                raise HttpError(403, err)
            container = body.get("Container")
            if not isinstance(container, str) or not container:
                raise HttpError(403, "Container is required")
            full_container, cerr = await self.check_owned("container", container)
            if cerr:
                raise HttpError(404, f"No such container: {container}", True)
            body["Container"] = full_container
            ep = body.get("EndpointConfig")
            if ep is not None and not is_empty(ep):
                if not isinstance(ep, dict):
                    raise HttpError(400, "invalid JSON body")
                eerr = check_unknown(ep, ENDPOINT_ALLOWED, "EndpointConfig.")
                if eerr:
                    raise HttpError(403, eerr)
            return json.dumps(body, separators=(",", ":")).encode("utf-8")

        def validate_volume_create(self, body):
            if not isinstance(body, dict):
                raise HttpError(400, "invalid JSON body")
            err = check_unknown(body, VOLUME_ALLOWED, "")
            if err:
                raise HttpError(403, err)
            if body.get("Driver", "") not in ("", "local"):
                raise HttpError(403, "Driver is not allowed")
            labels = dict(body.get("Labels") or {})
            labels[self.label_key] = self.label_value
            body["Labels"] = labels
            return json.dumps(body, separators=(",", ":")).encode("utf-8")


    async def h_pass(app, method, path, groups, query, header_map, body):
        return path + ("?" + encode_query(query) if query else ""), None, None


    async def h_image_create(app, method, path, groups, query, header_map, body):
        if set(query) - {"fromImage", "tag", "platform"}:
            raise HttpError(403, "images/create query parameter is not allowed")
        from_image = query.get("fromImage")
        if not from_image or not IMG_RE.fullmatch(from_image):
            raise HttpError(403, "fromImage is not allowed")
        return path + "?" + encode_query(query), None, None


    async def h_list_containers(app, method, path, groups, query, header_map, body):
        inject_label_filter(query, app.label_key, app.label_value)
        return path + "?" + encode_query(query), None, app.list_filter("array")


    async def h_create_container(app, method, path, groups, query, header_map, body):
        if set(query) - {"name", "platform"}:
            raise HttpError(403, "containers/create query parameter is not allowed")
        new_body = await app.validate_container_create(parse_json_body(body))
        return path + ("?" + encode_query(query) if query else ""), new_body, None


    async def h_own_container(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("container", raw_id)
        if err:
            raise HttpError(404, f"No such container: {raw_id}", True)
        suffix = path[len("/containers/" + raw_id):]
        return "/containers/" + full_id + suffix + ("?" + encode_query(query) if query else ""), None, None


    async def h_own_container_archive(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("container", raw_id)
        if err:
            raise HttpError(404, f"No such container: {raw_id}", True)
        upath = f"/containers/{full_id}/archive" + ("?" + encode_query(query) if query else "")
        if method == "PUT":
            length = header_map.get("content-length")
            chunked = "chunked" in (header_map.get("transfer-encoding") or "").lower()
            body_mode = ("stream", int(length) if length is not None else None, chunked)
        else:
            body_mode = None
        return upath, body_mode, None


    async def h_create_exec(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("container", raw_id)
        if err:
            raise HttpError(404, f"No such container: {raw_id}", True)
        new_body = app.validate_exec_create(parse_json_body(body))
        return f"/containers/{full_id}/exec", new_body, None


    async def h_delete_container(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("container", raw_id)
        if err:
            raise HttpError(404, f"No such container: {raw_id}", True)
        kept = {k: v for k, v in query.items() if k in ("force", "v")}
        return f"/containers/{full_id}" + ("?" + encode_query(kept) if kept else ""), None, None


    async def h_own_exec(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("exec", raw_id)
        if err:
            raise HttpError(404, f"No such exec instance: {raw_id}", True)
        suffix = path[len("/exec/" + raw_id):]
        return "/exec/" + full_id + suffix, None, None


    async def h_list_networks(app, method, path, groups, query, header_map, body):
        inject_label_filter(query, app.label_key, app.label_value)
        return path + "?" + encode_query(query), None, app.list_filter("array")


    async def h_create_network(app, method, path, groups, query, header_map, body):
        new_body = app.validate_network_create(parse_json_body(body))
        return path, new_body, None


    async def h_own_network_or_default(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        if raw_id in ("bridge", "host", "none"):
            return path + ("?" + encode_query(query) if query else ""), None, None
        full_id, err = await app.check_owned("network", raw_id)
        if err:
            raise HttpError(404, f"No such network: {raw_id}", True)
        return "/networks/" + full_id + ("?" + encode_query(query) if query else ""), None, None


    async def h_network_connect(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_net, err = await app.check_owned("network", raw_id)
        if err:
            raise HttpError(404, f"No such network: {raw_id}", True)
        new_body = await app.validate_connect(parse_json_body(body))
        suffix = path[len("/networks/" + raw_id):]
        return "/networks/" + full_net + suffix, new_body, None


    async def h_delete_network(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("network", raw_id)
        if err:
            raise HttpError(404, f"No such network: {raw_id}", True)
        return "/networks/" + full_id, None, None


    async def h_list_volumes(app, method, path, groups, query, header_map, body):
        inject_label_filter(query, app.label_key, app.label_value)
        return path + "?" + encode_query(query), None, app.list_filter("volumes")


    async def h_create_volume(app, method, path, groups, query, header_map, body):
        new_body = app.validate_volume_create(parse_json_body(body))
        return path, new_body, None


    async def h_own_volume(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("volume", raw_id)
        if err:
            raise HttpError(404, f"No such volume: {raw_id}", True)
        return "/volumes/" + full_id, None, None


    async def h_delete_volume(app, method, path, groups, query, header_map, body):
        raw_id = groups["id"]
        full_id, err = await app.check_owned("volume", raw_id)
        if err:
            raise HttpError(404, f"No such volume: {raw_id}", True)
        kept = {k: v for k, v in query.items() if k == "force"}
        return "/volumes/" + full_id + ("?" + encode_query(kept) if kept else ""), None, None


    ROUTES = [
        ({"GET", "HEAD"}, re.compile(r"^/_ping$"), "pass"),
        ({"GET"}, re.compile(r"^/version$"), "pass"),
        ({"GET"}, re.compile(r"^/info$"), "pass"),
        ({"GET"}, re.compile(r"^/images/json$"), "pass"),
        ({"GET"}, re.compile(r"^/images/(?P<img>.+)/json$"), "pass"),
        ({"POST"}, re.compile(r"^/images/create$"), "image_create"),
        ({"GET"}, re.compile(r"^/containers/json$"), "list_containers"),
        ({"POST"}, re.compile(r"^/containers/create$"), "create_container"),
        ({"GET"}, re.compile(r"^/containers/(?P<id>" + ID_RE_STR + r")/json$"), "own_container"),
        ({"POST"}, re.compile(r"^/containers/(?P<id>" + ID_RE_STR + r")/(start|stop|restart|kill|wait|pause|unpause|resize)$"), "own_container"),
        ({"POST"}, re.compile(r"^/containers/(?P<id>" + ID_RE_STR + r")/attach$"), "own_container"),
        ({"GET"}, re.compile(r"^/containers/(?P<id>" + ID_RE_STR + r")/logs$"), "own_container"),
        ({"GET", "HEAD", "PUT"}, re.compile(r"^/containers/(?P<id>" + ID_RE_STR + r")/archive$"), "own_container_archive"),
        ({"POST"}, re.compile(r"^/containers/(?P<id>" + ID_RE_STR + r")/exec$"), "create_exec"),
        ({"DELETE"}, re.compile(r"^/containers/(?P<id>" + ID_RE_STR + r")$"), "delete_container"),
        ({"POST"}, re.compile(r"^/exec/(?P<id>" + ID_RE_STR + r")/start$"), "own_exec"),
        ({"POST"}, re.compile(r"^/exec/(?P<id>" + ID_RE_STR + r")/resize$"), "own_exec"),
        ({"GET"}, re.compile(r"^/exec/(?P<id>" + ID_RE_STR + r")/json$"), "own_exec"),
        ({"GET"}, re.compile(r"^/networks$"), "list_networks"),
        ({"POST"}, re.compile(r"^/networks/create$"), "create_network"),
        ({"GET"}, re.compile(r"^/networks/(?P<id>" + ID_RE_STR + r")$"), "own_network_or_default"),
        ({"POST"}, re.compile(r"^/networks/(?P<id>" + ID_RE_STR + r")/(connect|disconnect)$"), "network_connect"),
        ({"DELETE"}, re.compile(r"^/networks/(?P<id>" + ID_RE_STR + r")$"), "delete_network"),
        ({"GET"}, re.compile(r"^/volumes$"), "list_volumes"),
        ({"POST"}, re.compile(r"^/volumes/create$"), "create_volume"),
        ({"GET"}, re.compile(r"^/volumes/(?P<id>" + ID_RE_STR + r")$"), "own_volume"),
        ({"DELETE"}, re.compile(r"^/volumes/(?P<id>" + ID_RE_STR + r")$"), "delete_volume"),
    ]

    ROUTE_HANDLERS = {
        "pass": h_pass,
        "image_create": h_image_create,
        "list_containers": h_list_containers,
        "create_container": h_create_container,
        "own_container": h_own_container,
        "own_container_archive": h_own_container_archive,
        "create_exec": h_create_exec,
        "delete_container": h_delete_container,
        "own_exec": h_own_exec,
        "list_networks": h_list_networks,
        "create_network": h_create_network,
        "own_network_or_default": h_own_network_or_default,
        "network_connect": h_network_connect,
        "delete_network": h_delete_network,
        "list_volumes": h_list_volumes,
        "create_volume": h_create_volume,
        "own_volume": h_own_volume,
        "delete_volume": h_delete_volume,
    }


    def match_route(method, path):
        for methods, pattern, kind in ROUTES:
            if method in methods:
                match = pattern.match(path)
                if match:
                    return kind, match.groupdict()
        return None, None


    async def handle_one_request(app, method, target, headers, reader, writer):
        # Errors raised after the request body (if any) has been fully consumed can keep the
        # connection alive; errors that may leave unread bytes in the stream must close it.
        streamed = False
        try:
            raw_path, raw_query = split_target(target)
            path = normalize_path(raw_path)
            if sum(1 for k, _ in headers if k.lower() == "content-length") > 1:
                raise HttpError(400, "duplicate Content-Length header", close=True)
            if sum(1 for k, _ in headers if k.lower() == "transfer-encoding") > 1:
                raise HttpError(400, "duplicate Transfer-Encoding header", close=True)
            header_map = {k.lower(): v for k, v in headers}
            if header_map.get("content-length") is not None and header_map.get("transfer-encoding") is not None:
                raise HttpError(400, "Content-Length and Transfer-Encoding must not both be present", close=True)
            transfer_encoding = header_map.get("transfer-encoding")
            if transfer_encoding is not None and transfer_encoding.strip().lower() != "chunked":
                raise HttpError(400, "unsupported Transfer-Encoding", close=True)
            query = parse_query(raw_query)
            kind, groups = match_route(method, path)
            if kind is None:
                raise HttpError(403, f"{method} {path} is not allowed")
            if header_map.get("expect", "").lower() == "100-continue":
                writer.write(b"HTTP/1.1 100 Continue\r\n\r\n")
                await writer.drain()
            client_wants_upgrade = header_map.get("connection", "").lower() == "upgrade" and header_map.get("upgrade", "").lower() == "tcp"
            streamed = kind == "own_container_archive" and method == "PUT"
            has_body = method in ("POST", "PUT") or header_map.get("content-length") is not None or "chunked" in (header_map.get("transfer-encoding") or "").lower()
            body = None
            if not streamed and has_body:
                body = await read_bounded_body_from_client(reader, header_map, JSON_LIMIT)
            upath, body_mode, filter_fn = await ROUTE_HANDLERS[kind](app, method, path, groups, query, header_map, body)
            return await forward_request(app, method, upath, headers, body_mode, filter_fn, reader, writer, client_wants_upgrade)
        except HttpError as exc:
            close = streamed or exc.status == 413 or isinstance(exc, UpstreamUnavailable) or exc.close
            await write_error(writer, exc.status, exc.message, exc.docker_style, close)
            return close
        except (ValueError, TypeError, AttributeError, KeyError, UnicodeDecodeError):
            await write_error(writer, 400, "invalid request", False)
            return True


    async def handle_connection(app, reader, writer):
        try:
            while True:
                try:
                    parsed = await read_request_line_and_headers(reader)
                except HttpError as exc:
                    await write_error(writer, exc.status, exc.message, exc.docker_style)
                    break
                if parsed is None:
                    break
                method, target, headers = parsed
                close = await handle_one_request(app, method, target, headers, reader, writer)
                if close:
                    break
        except (ConnectionError, OSError, asyncio.IncompleteReadError):
            pass
        finally:
            try:
                writer.close()
            except Exception:
                pass


    async def run_proxy(config):
        app = ProxyPolicy(config)
        listen_path = config["listen"]
        try:
            os.unlink(listen_path)
        except FileNotFoundError:
            pass
        old_umask = os.umask(0o077)
        try:
            server = await asyncio.start_unix_server(lambda r, w: handle_connection(app, r, w), path=listen_path, limit=1 << 20)
        finally:
            os.umask(old_umask)
        mode = 0o600 if config["socketMode"] == "0600" else 0o660
        os.chmod(listen_path, mode)
        loop = asyncio.get_running_loop()
        stop = loop.create_future()

        def _term():
            if not stop.done():
                stop.set_result(None)

        loop.add_signal_handler(signal.SIGTERM, _term)
        try:
            async with server:
                await stop
        finally:
            server.close()
            await server.wait_closed()
        return 0


    TOOLS_SCHEMA = {
        "ps": {"type": "object", "properties": {"all": {"type": "boolean"}}, "additionalProperties": False},
        "logs": {
            "type": "object",
            "properties": {
                "container": {"type": "string", "pattern": ID_RE_STR, "maxLength": 128},
                "tail": {"type": "integer", "minimum": 1, "maximum": 10000},
                "timestamps": {"type": "boolean"},
            },
            "required": ["container"],
            "additionalProperties": False,
        },
        "rm": {
            "type": "object",
            "properties": {"container": {"type": "string", "pattern": ID_RE_STR, "maxLength": 128}},
            "required": ["container"],
            "additionalProperties": False,
        },
    }


    def envelope(tool, status="ok", result=None, error=None, duration=0):
        return {"schemaVersion": 1, "tool": tool, "status": status, "durationMs": duration, "result": result, "error": error}


    class McpTools:
        def __init__(self, app):
            self.app = app

        async def call(self, name, args):
            started = time.monotonic()
            if name not in TOOLS_SCHEMA:
                return envelope(name, "invalid_arguments", error={"message": "unknown tool"})
            if not isinstance(args, dict):
                return envelope(name, "invalid_arguments", error={"message": "invalid arguments"})
            try:
                if name == "ps":
                    result = await self.ps(args)
                elif name == "logs":
                    result = await self.logs(args)
                else:
                    result = await self.rm(args)
                return envelope(name, "ok", result=result, duration=int((time.monotonic() - started) * 1000))
            except HttpError as exc:
                if isinstance(exc, UpstreamUnavailable):
                    status = "upstream_unavailable"
                elif exc.status == 404:
                    status = "not_found"
                elif exc.status in (400, 403):
                    status = "invalid_arguments"
                else:
                    status = "upstream_error"
                return envelope(name, status, error={"message": exc.message}, duration=int((time.monotonic() - started) * 1000))
            except (OSError, ConnectionError):
                return envelope(name, "upstream_unavailable", error={"message": "upstream unavailable"}, duration=int((time.monotonic() - started) * 1000))

        async def ps(self, args):
            if set(args) - {"all"}:
                raise HttpError(400, "invalid arguments")
            all_flag = args.get("all", True)
            if not isinstance(all_flag, bool):
                raise HttpError(400, "invalid arguments")
            query = {"all": "1" if all_flag else "0"}
            inject_label_filter(query, self.app.label_key, self.app.label_value)
            status, _, body = await self.app.upstream_simple("GET", "/containers/json?" + encode_query(query))
            if status != 200:
                raise HttpError(502, "upstream error")
            try:
                data = json.loads(body) if body else []
            except ValueError as exc:
                raise HttpError(502, "upstream error") from exc
            if not isinstance(data, list):
                raise HttpError(502, "upstream error")
            return [i for i in data if isinstance(i, dict) and (i.get("Labels") or {}).get(self.app.label_key) == self.app.label_value]

        async def logs(self, args):
            if set(args) - {"container", "tail", "timestamps"}:
                raise HttpError(400, "invalid arguments")
            container = args.get("container")
            if not isinstance(container, str) or not ID_RE.fullmatch(container):
                raise HttpError(400, "invalid arguments")
            tail = args.get("tail", 200)
            if not isinstance(tail, int) or isinstance(tail, bool) or not 1 <= tail <= 10000:
                raise HttpError(400, "invalid arguments")
            timestamps = args.get("timestamps", False)
            if not isinstance(timestamps, bool):
                raise HttpError(400, "invalid arguments")
            full_id, labels, err = await self.app.resolve("container", container)
            if err or labels.get(self.app.label_key) != self.app.label_value:
                raise HttpError(404, f"No such container: {container}", True)
            _, _, inspect_body = await self.app.upstream_simple("GET", f"/containers/{full_id}/json")
            try:
                inspect_data = json.loads(inspect_body)
            except ValueError as exc:
                raise HttpError(502, "upstream error") from exc
            tty = inspect_data.get("Config", {}).get("Tty", False)
            query = {"stdout": "1", "stderr": "1", "tail": str(tail), "timestamps": "1" if timestamps else "0"}
            status, _, raw = await self.app.upstream_simple("GET", f"/containers/{full_id}/logs?" + encode_query(query))
            if status != 200:
                raise HttpError(502, "upstream error")
            return demux_logs(raw, tty)

        async def rm(self, args):
            if set(args) - {"container"}:
                raise HttpError(400, "invalid arguments")
            container = args.get("container")
            if not isinstance(container, str) or not ID_RE.fullmatch(container):
                raise HttpError(400, "invalid arguments")
            full_id, err = await self.app.check_owned("container", container)
            if err:
                raise HttpError(404, f"No such container: {container}", True)
            status, _, _ = await self.app.upstream_simple("DELETE", f"/containers/{full_id}?force=1&v=1")
            if status not in (204, 404):
                raise HttpError(502, "upstream error")
            return {"removed": True}


    async def run_mcp(config):
        app = ProxyPolicy(config)
        tools = McpTools(app)

        async def list_tools(ctx, params):
            return ListToolsResult(tools=[Tool(name=n, description="Docker container operation", input_schema=s) for n, s in TOOLS_SCHEMA.items()])

        async def call_tool(ctx, params):
            result = await tools.call(params.name, params.arguments or {})
            return CallToolResult(content=[TextContent(type="text", text=json.dumps(result, separators=(",", ":")))], is_error=result["status"] != "ok")

        server = Server("docker-mcp", on_list_tools=list_tools, on_call_tool=call_tool)
        async with stdio_server() as streams:
            await server.run(streams[0], streams[1], server.create_initialization_options())


    async def run_cleanup(config):
        app = ProxyPolicy(config)
        try:
            await app.upstream_simple("GET", "/_ping")
        except HttpError:
            print("note: upstream not available; nothing to clean up", file=sys.stderr)
            return 0
        failures = []
        for kind, list_path, shape in (
            ("container", "/containers/json?all=1", "array"),
            ("network", "/networks", "array"),
            ("volume", "/volumes", "volumes"),
        ):
            try:
                lstatus, _, lbody = await app.upstream_simple("GET", list_path)
            except HttpError as exc:
                failures.append(f"list {kind}s: {exc.message}")
                continue
            if lstatus != 200:
                failures.append(f"list {kind}s: upstream status {lstatus}")
                continue
            try:
                data = json.loads(lbody) if lbody else ([] if shape != "volumes" else {})
            except ValueError:
                failures.append(f"list {kind}s: invalid upstream JSON")
                continue
            if shape == "volumes":
                if not isinstance(data, dict):
                    failures.append(f"list {kind}s: invalid upstream JSON")
                    continue
                items = data.get("Volumes") or []
            else:
                items = data
            if not isinstance(items, list):
                failures.append(f"list {kind}s: invalid upstream JSON")
                continue
            for item in items:
                raw_id = item.get("Name") if kind == "volume" else item.get("Id")
                if not raw_id:
                    continue
                try:
                    full_id, err = await app.check_owned(kind, raw_id)
                except HttpError as exc:
                    failures.append(f"check {kind} {raw_id}: {exc.message}")
                    continue
                if err:
                    continue
                delete_path = {
                    "container": f"/containers/{full_id}?force=1&v=1",
                    "network": f"/networks/{full_id}",
                    "volume": f"/volumes/{full_id}",
                }[kind]
                try:
                    dstatus, _, _ = await app.upstream_simple("DELETE", delete_path)
                except HttpError as exc:
                    failures.append(f"delete {kind} {full_id}: {exc.message}")
                    continue
                if dstatus not in (200, 204, 404):
                    failures.append(f"delete {kind} {full_id}: status {dstatus}")
        for line in failures:
            print(line, file=sys.stderr)
        return 1 if failures else 0


    def load_config(path):
        try:
            with open(path, encoding="utf-8") as f:
                config = json.load(f)
        except (OSError, ValueError) as exc:
            raise SystemExit("invalid config") from exc
        if not isinstance(config, dict) or set(config) != CONFIG_KEYS:
            raise SystemExit("invalid config")
        if config.get("schemaVersion") != 1:
            raise SystemExit("invalid config")
        role = config.get("role")
        if role not in ("session", "system"):
            raise SystemExit("invalid config")
        label_key = config.get("labelKey")
        if not isinstance(label_key, str) or not LABEL_KEY_RE.fullmatch(label_key):
            raise SystemExit("invalid config")
        label_value = config.get("labelValue")
        if role == "session":
            if not isinstance(label_value, str) or not SESSION_LABEL_VALUE_RE.fullmatch(label_value):
                raise SystemExit("invalid config")
        elif label_value != "1":
            raise SystemExit("invalid config")
        for key in ("upstream", "listen"):
            value = config.get(key)
            if not isinstance(value, str) or not CONFIG_PATH_RE.fullmatch(value):
                raise SystemExit("invalid config")
        expected_mode = "0600" if role == "session" else "0660"
        if config.get("socketMode") != expected_mode:
            raise SystemExit("invalid config")
        if not isinstance(config.get("allowHostNetwork"), bool):
            raise SystemExit("invalid config")
        return config


    def usage():
        print("usage: docker-mcp (proxy|mcp|cleanup) --config FILE", file=sys.stderr)


    def cli():
        argv = sys.argv[1:]
        if not argv or argv[0] not in ("proxy", "mcp", "cleanup"):
            usage()
            sys.exit(2)
        mode = argv[0]
        rest = argv[1:]
        if len(rest) != 2 or rest[0] != "--config":
            usage()
            sys.exit(2)
        config = load_config(rest[1])
        if mode in ("mcp", "cleanup") and config["role"] != "session":
            usage()
            sys.exit(2)
        if mode == "proxy":
            sys.exit(asyncio.run(run_proxy(config)))
        elif mode == "mcp":
            asyncio.run(run_mcp(config))
        else:
            sys.exit(asyncio.run(run_cleanup(config)))


    if __name__ == "__main__":
        cli()
    '';
  };
in
python3Packages.buildPythonApplication {
  pname = "docker-mcp";
  version = "0.1.0";
  pyproject = false;
  src = serverSource;
  propagatedBuildInputs = [ python3Packages.mcp ];
  dontUnpack = false;
  installPhase = ''
    install -Dm755 server.py $out/libexec/docker-mcp/server.py
    makeWrapper ${python.interpreter} $out/bin/docker-mcp \
      --add-flags "$out/libexec/docker-mcp/server.py"
  '';
  nativeBuildInputs = [ makeWrapper ];
  passthru.python = python3Packages.python;
  meta.mainProgram = "docker-mcp";
}
