import contextlib
from email.message import Message
import importlib.util
import io
import json
import os
from pathlib import Path
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import unittest
from unittest.mock import MagicMock, patch
import urllib.error
import zipfile


spec = importlib.util.spec_from_file_location("edge_publisher", Path(__file__).parents[1] / "publish-edge-extension.py")
edge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(edge)

PRODUCT_ID = "16eb371a-f6d5-4792-8be6-83e973505394"
UPLOAD_ID = "a1111111-1111-4111-8111-111111111111"
SUBMISSION_ID = "b2222222-2222-4222-8222-222222222222"


def package(manifest=None, name="manifest.json"):
    data = io.BytesIO()
    if manifest is None:
        manifest = {"manifest_version": 3, "name": "酷的下载器", "version": "1.6.3"}
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr(name, json.dumps(manifest, ensure_ascii=False))
    return data.getvalue()


def response(status=200, data=None, location=None):
    result = MagicMock()
    result.__enter__.return_value = result
    result.status = status
    result.headers = Message()
    if location:
        result.headers["Location"] = location
    result.read.return_value = json.dumps(data).encode("utf-8")
    return result


class EdgePackageTests(unittest.TestCase):
    def test_changed_name_is_accepted_without_development_key(self):
        manifest = edge.validate_package(package(), "1.6.3", "Public download test; no credentials required.")
        self.assertEqual(manifest["name"], "酷的下载器")

    def test_wrong_zip_version_development_key_or_manifest_are_rejected(self):
        fixtures = [
            b"not a zip",
            package(name="nested/manifest.json"),
            package({"manifest_version": 3, "name": "test", "version": "1.6.2"}),
            package({"manifest_version": 3, "name": "test", "version": "1.6.3", "key": "public-key"}),
            package({"manifest_version": 2, "name": "test", "version": "1.6.3"}),
            package([]),
        ]
        for fixture in fixtures:
            with self.subTest(fixture=fixture[:12]), self.assertRaises(edge.PublishError):
                edge.validate_package(fixture, "1.6.3", "Reviewer notes")

    def test_empty_or_overlong_notes_and_invalid_version_are_rejected(self):
        for version, notes in [("1.6.3", ""), ("1.6.3", "a" * 2000), ("ext-v1.6.3", "Notes")]:
            with self.subTest(version=version, length=len(notes)), self.assertRaises(edge.PublishError):
                edge.validate_package(package(), version, notes)

    def test_dry_run_does_not_need_credentials_or_construct_an_api_client(self):
        args = ["publish-edge-extension.py", "--package", "test.zip", "--version", "1.6.3", "--notes", "notes.md", "--dry-run"]
        with patch("sys.argv", args), patch.object(Path, "read_bytes", return_value=package()), \
                patch.object(Path, "read_text", return_value="Reviewer notes"), \
                patch.dict(os.environ, {"EDGE_API_KEY": "", "EDGE_CLIENT_ID": "", "GITHUB_STEP_SUMMARY": ""}), \
                patch.object(edge, "EdgePublisher") as client, contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(edge.main(), 0)
            client.assert_not_called()
            self.assertIn("未调用 Edge API", output.getvalue())


class EdgeAPITests(unittest.TestCase):
    def setUp(self):
        self.publisher = edge.EdgePublisher(PRODUCT_ID, "test-client-id", "test-api-key")
        self.publisher.opener = MagicMock()
        self.output = io.StringIO()
        self.capture = contextlib.redirect_stdout(self.output)
        self.capture.__enter__()
        self.addCleanup(self.capture.__exit__, None, None, None)

    def requests(self):
        return [call.args[0] for call in self.publisher.opener.open.call_args_list]

    def test_upload_is_confirmed_before_submission_and_utf8_notes_are_sent_as_json(self):
        path = self.publisher.path
        self.publisher.opener.open.side_effect = [
            response(202, location=UPLOAD_ID),
            response(data={"status": "InProgress"}),
            response(data={"status": "Succeeded"}),
            response(202, location=edge.API_ROOT + f"{path}/operations/{SUBMISSION_ID}"),
            response(data={"status": "Succeeded"}),
        ]
        payload = package()
        notes = "测试步骤：下载公开文件。"
        with patch.object(edge.time, "sleep"):
            operation_id = self.publisher.submit(payload, notes)
        self.assertEqual(operation_id, SUBMISSION_ID)
        requests = self.requests()
        self.assertEqual([r.method for r in requests], ["POST", "GET", "GET", "POST", "GET"])
        self.assertEqual(requests[0].data, payload)
        self.assertEqual(requests[0].get_header("Content-type"), "application/zip")
        self.assertEqual(requests[0].get_header("Authorization"), "ApiKey test-api-key")
        self.assertEqual(requests[0].get_header("X-clientid"), "test-client-id")
        self.assertEqual(json.loads(requests[3].data), {"notes": notes})
        self.assertEqual(requests[3].get_header("Content-type"), "application/json")

    def test_failed_package_processing_never_creates_a_submission(self):
        self.publisher.opener.open.side_effect = [
            response(202, location=UPLOAD_ID),
            response(data={"status": "Failed", "errorCode": "InvalidPackage", "message": "Invalid manifest"}),
        ]
        with self.assertRaisesRegex(edge.PublishError, "InvalidPackage"):
            self.publisher.submit(package(), "Notes")
        self.assertEqual([r.method for r in self.requests()], ["POST", "GET"])

    def test_existing_in_review_submission_is_reported_as_failure(self):
        self.publisher.opener.open.side_effect = [
            response(202, location=UPLOAD_ID),
            response(data={"status": "Succeeded"}),
            response(202, location=SUBMISSION_ID),
            response(data={"status": "Failed", "errorCode": "InProgressSubmission"}),
        ]
        with self.assertRaisesRegex(edge.PublishError, "InProgressSubmission"):
            self.publisher.submit(package(), "Notes")

    def test_auth_error_is_not_retried_and_echoed_credentials_are_redacted(self):
        body = io.BytesIO(json.dumps({"message": "test-api-key test-client-id"}).encode())
        self.publisher.opener.open.side_effect = urllib.error.HTTPError(edge.API_ROOT, 401, "Unauthorized", {}, body)
        with self.assertRaises(edge.PublishError) as failure:
            self.publisher.submit(package(), "Notes")
        self.assertIn("HTTP 401", str(failure.exception))
        self.assertNotIn("test-api-key", str(failure.exception))
        self.assertNotIn("test-client-id", str(failure.exception))
        self.assertEqual(len(self.requests()), 1)

    def test_uncertain_post_is_not_automatically_repeated(self):
        self.publisher.opener.open.side_effect = urllib.error.URLError("connection lost")
        with self.assertRaisesRegex(edge.PublishError, "请求结果未确认"):
            self.publisher.submit(package(), "Notes")
        self.assertEqual(len(self.requests()), 1)

    def test_missing_location_foreign_host_or_another_product_is_rejected(self):
        parent = f"{self.publisher.path}/draft/package"
        for location in [None, "https://example.com/operations/" + UPLOAD_ID,
                         edge.API_ROOT + f"products/{SUBMISSION_ID}/submissions/draft/package/operations/{UPLOAD_ID}"]:
            with self.subTest(location=location), self.assertRaises(edge.PublishError):
                self.publisher.operation_path(location, parent)
        relative = f"/v1/{parent}/operations/{UPLOAD_ID}"
        self.assertEqual(self.publisher.operation_path(relative, parent), parent + "/operations/" + UPLOAD_ID)

    def test_unknown_or_malformed_status_does_not_pass(self):
        for state in [{"status": "Queued"}, [], {"status": "Succeeded", "errorCode": "UnexpectedError"}]:
            self.publisher.opener.open.return_value = response(data=state)
            with self.subTest(state=state), self.assertRaises(edge.PublishError):
                self.publisher.wait(f"{self.publisher.path}/operations/{UPLOAD_ID}", "上传")

    def test_poll_timeout_is_not_reported_as_success(self):
        with patch.object(edge.time, "monotonic", side_effect=[0, edge.OPERATION_TIMEOUT + 1]), \
                self.assertRaisesRegex(edge.PublishError, "确认超时"):
            self.publisher.wait(f"{self.publisher.path}/operations/{UPLOAD_ID}", "上传")
        self.publisher.opener.open.assert_not_called()

    def test_real_http_redirect_does_not_forward_credentials(self):
        paths = []

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                paths.append(self.path)
                self.send_response(302)
                self.send_header("Location", "/unexpected-target")
                self.end_headers()

            def do_GET(self):
                paths.append(self.path)
                self.send_response(200)
                self.end_headers()

            def log_message(self, *args):
                pass

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            self.publisher.opener = edge.urllib.request.build_opener(edge.NoRedirect())
            try:
                with patch.object(edge, "API_ROOT", f"http://127.0.0.1:{server.server_port}/"), \
                        self.assertRaisesRegex(edge.PublishError, "HTTP 302"):
                    self.publisher.request("POST", "upload", b"zip", "application/zip")
            finally:
                server.shutdown()
                worker.join(timeout=5)
                self.assertFalse(worker.is_alive())
        self.assertEqual(paths, ["/upload"])

    def test_wrong_product_identity_or_missing_credentials_fail_before_network(self):
        for product_id, client, key in [("jdhmkamdcopbfncobohjooccnkmfmepg", "client", "key"),
                                        (PRODUCT_ID, "", "key"), (PRODUCT_ID, "client", "")]:
            with self.subTest(product_id=product_id), self.assertRaises(edge.PublishError):
                edge.EdgePublisher(product_id, client, key)


if __name__ == "__main__":
    unittest.main()
