#!/usr/bin/env python3
"""Upload an existing Edge ZIP and submit it for review with Publish API v1.1."""

import argparse
import io
import json
import os
from pathlib import Path
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile


# API v1.1 uses ApiKey authentication with the documented /v1 routes.
API_ROOT = "https://api.addons.microsoftedge.microsoft.com/v1/"
REQUEST_TIMEOUT = 30
OPERATION_TIMEOUT = 600
POLL_INTERVAL = 10


class PublishError(Exception):
    pass


def redact(value):
    text = str(value)
    for name in ("EDGE_API_KEY", "EDGE_CLIENT_ID"):
        secret = os.environ.get(name, "").strip()
        if secret:
            text = text.replace(secret, "[REDACTED]")
    return " ".join(text.split())[:1200]


def validate_package(package, version, notes):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise PublishError("拓展版本必须为 major.minor.patch。")
    if not 0 < len(notes) < 2000:
        raise PublishError("审核备注必须非空且少于 2000 个字符。")
    try:
        with zipfile.ZipFile(io.BytesIO(package)) as archive:
            manifest = json.loads(archive.read("manifest.json"))
    except (zipfile.BadZipFile, KeyError, ValueError, UnicodeError) as error:
        raise PublishError("安装包必须是有效 ZIP，且根目录包含有效 manifest.json。") from error
    if not isinstance(manifest, dict):
        raise PublishError("manifest.json 必须为 JSON 对象。")
    if manifest.get("manifest_version") != 3:
        raise PublishError("Edge 更新包必须使用 Manifest V3。")
    if manifest.get("version") != version:
        raise PublishError("ZIP 中的版本与发布标签不一致，停止提交。")
    if "key" in manifest:
        raise PublishError("检测到开发公钥 key，请使用 Edge 商店 ZIP。")
    if not isinstance(manifest.get("name"), str) or not manifest["name"].strip():
        raise PublishError("安装包缺少拓展名称。")
    return manifest


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, new_url):
        # Never forward the API key to a redirect target.
        return None


class EdgePublisher:
    def __init__(self, product_id, client_id, api_key):
        try:
            self.product_id = str(uuid.UUID(product_id))
        except (ValueError, AttributeError) as error:
            raise PublishError("EDGE_PRODUCT_ID 必须是商品的 GUID，不能使用 CRX ID 或 Store ID。") from error
        if not client_id.strip() or not api_key.strip():
            raise PublishError("请在 GitHub Actions Secrets 配置 EDGE_CLIENT_ID 和 EDGE_API_KEY。")
        self.client_id = client_id.strip()
        self.api_key = api_key.strip()
        if any(character in self.client_id + self.api_key for character in "\r\n"):
            raise PublishError("API 凭据不能包含换行。")
        self.path = f"products/{self.product_id}/submissions"
        self.opener = urllib.request.build_opener(NoRedirect())

    def safe(self, value):
        return redact(str(value).replace(self.api_key, "[REDACTED]").replace(self.client_id, "[REDACTED]"))

    def details(self, data):
        if not isinstance(data, dict):
            return "服务未返回有效的错误详情。"
        fields = {key: data[key] for key in ("errorCode", "message", "errors") if data.get(key)}
        return self.safe(json.dumps(fields, ensure_ascii=False)) if fields else "服务未提供错误详情。"

    def request(self, method, path, body=None, content_type=None, timeout=REQUEST_TIMEOUT):
        headers = {
            "Authorization": f"ApiKey {self.api_key}",
            "X-ClientID": self.client_id,
            "Accept": "application/json",
        }
        if content_type:
            headers["Content-Type"] = content_type
        request = urllib.request.Request(API_ROOT + path, data=body, headers=headers, method=method)
        try:
            with self.opener.open(request, timeout=timeout) as response:
                status, response_headers, payload = response.status, response.headers, response.read()
        except urllib.error.HTTPError as error:
            try:
                details = self.details(json.loads(error.read()))
            except (ValueError, UnicodeError):
                details = "服务未返回 JSON 错误详情。"
            raise PublishError(f"Edge API 返回 HTTP {error.code}：{details} 不自动重发，请先检查 Partner Center。") from error
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            raise PublishError("Edge API 请求结果未确认；不自动重发，请先检查 Partner Center 后再重试。") from error
        expected = 202 if method == "POST" else 200
        if status != expected:
            raise PublishError(f"Edge API 返回非预期 HTTP {status}；请先检查 Partner Center。")
        return response_headers, payload

    def operation_path(self, location, parent):
        if not location:
            raise PublishError("API 未返回 Location，无法确认操作结果；请先检查 Partner Center。")
        prefix = f"{parent}/operations/"
        location = location.strip()
        try:
            operation_id = str(uuid.UUID(location))
        except ValueError:
            parsed = urllib.parse.urlsplit(urllib.parse.urljoin(API_ROOT, location))
            origin = urllib.parse.urlsplit(API_ROOT)
            expected_prefix = "/v1/" + prefix
            if (parsed.scheme != origin.scheme or parsed.netloc != origin.netloc
                    or parsed.query or parsed.fragment or not parsed.path.startswith(expected_prefix)):
                raise PublishError("API 返回的操作地址不属于当前商品，已停止查询以保护凭据。")
            try:
                operation_id = str(uuid.UUID(parsed.path[len(expected_prefix):]))
            except ValueError as error:
                raise PublishError("API 返回的操作 ID 无效。") from error
        return prefix + operation_id

    def wait(self, path, phase):
        deadline = time.monotonic() + OPERATION_TIMEOUT
        operation_id = path.rsplit("/", 1)[-1]
        print(f"{phase}操作 ID：{operation_id}", flush=True)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise PublishError(f"{phase}确认超时，操作 ID {operation_id}；请先检查 Partner Center，不要直接重复提交。")
            _, payload = self.request("GET", path, timeout=min(REQUEST_TIMEOUT, remaining))
            try:
                result = json.loads(payload)
            except (ValueError, UnicodeError) as error:
                raise PublishError(f"{phase}状态不是有效 JSON，请先检查 Partner Center。") from error
            if not isinstance(result, dict):
                raise PublishError(f"{phase}状态不是有效 JSON 对象。")
            status = result.get("status")
            if status == "Succeeded" and not result.get("errorCode"):
                print(f"{phase}成功。", flush=True)
                return operation_id
            if status == "Failed" or result.get("errorCode"):
                raise PublishError(f"{phase}失败：{self.details(result)} 请先检查 Partner Center 后再重试。")
            if status != "InProgress":
                raise PublishError(f"{phase}返回未知状态 {self.safe(status)}，停止提交。")
            time.sleep(min(POLL_INTERVAL, max(0, deadline - time.monotonic())))

    def submit(self, package, notes):
        upload_path = f"{self.path}/draft/package"
        headers, _ = self.request("POST", upload_path, package, "application/zip")
        self.wait(self.operation_path(headers.get("Location"), upload_path), "安装包处理")
        headers, _ = self.request(
            "POST", self.path, json.dumps({"notes": notes}, ensure_ascii=False).encode("utf-8"), "application/json"
        )
        return self.wait(self.operation_path(headers.get("Location"), self.path), "提交审核")


def summary(message):
    print(message, flush=True)
    summary_file = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_file:
        with Path(summary_file).open("a", encoding="utf-8") as output:
            output.write(message + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package", type=Path, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--notes", type=Path, required=True)
    parser.add_argument("--dry-run", action="store_true", help="Validate locally without calling the Edge API")
    args = parser.parse_args()
    try:
        package = args.package.read_bytes()
        notes = args.notes.read_text(encoding="utf-8").strip()
        validate_package(package, args.version, notes)
        if args.dry_run:
            summary(f"Edge {args.version} 预检查通过：商店 ZIP、版本和审核备注有效。未调用 Edge API。")
            return 0
        publisher = EdgePublisher(
            os.environ.get("EDGE_PRODUCT_ID", ""),
            os.environ.get("EDGE_CLIENT_ID", ""),
            os.environ.get("EDGE_API_KEY", ""),
        )
        operation_id = publisher.submit(package, notes)
        summary(f"Edge {args.version} 已提交审核。操作 ID：{operation_id}。审核结果及上架状态请在 Partner Center 查看。")
        return 0
    except (PublishError, OSError) as error:
        summary(f"Edge 更新提交失败：{redact(error)}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
