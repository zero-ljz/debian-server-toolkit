"""Behavioral regressions at external-command boundaries; Linux, no root required."""
import http.client
import http.server
import json
import os
import pwd
from pathlib import Path
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "ccc.sh"
FAKES = Path(__file__).with_name("fake_commands.py")


class RegressionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.crypto = tempfile.TemporaryDirectory(prefix="ccc-crypto-")
        cls.crypto_root = Path(cls.crypto.name)
        for name, days in (("old", 1), ("new", 90)):
            args = ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-subj", "/CN=example.com", "-addext", "subjectAltName=DNS:example.com",
                    "-days", str(days), "-keyout", str(cls.crypto_root / (name + ".key")),
                    "-out", str(cls.crypto_root / (name + ".crt"))]
            if name == "new":
                # Renew using the same domain key.
                args = ["openssl", "req", "-x509", "-key", str(cls.crypto_root / "old.key"),
                        "-subj", "/CN=example.com", "-addext", "subjectAltName=DNS:example.com",
                        "-days", str(days), "-out", str(cls.crypto_root / "new.crt")]
            subprocess.run(args, check=True, capture_output=True)
        for name, days in (("www_old", 1), ("www_new", 90), ("www_only", 90)):
            domains = "DNS:www.example.com"
            if name != "www_only":
                domains = "DNS:example.com," + domains
            subprocess.run(["openssl", "req", "-x509", "-key", str(cls.crypto_root / "old.key"),
                            "-subj", "/", "-addext", "subjectAltName=" + domains,
                            "-days", str(days), "-out", str(cls.crypto_root / (name + ".crt"))],
                           check=True, capture_output=True)
        # Fixed validity interval, independent of OpenSSL's handling of negative -days.
        shutil.copy(Path(__file__).with_name("fixtures") / "expired-www.pem",
                    cls.crypto_root / "www_expired.crt")

    @classmethod
    def tearDownClass(cls):
        cls.crypto.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ccc-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.state = {}
        self.save_state()
        self.definitions = self.root / "definitions.sh"
        shutil.copyfile(SCRIPT, self.definitions)
        self.run_as = {}
        if os.geteuid() == 0:
            user = pwd.getpwnam("nobody")
            self.run_as = dict(user=user.pw_uid, group=user.pw_gid, extra_groups=[])
            os.chown(self.definitions, user.pw_uid, user.pw_gid)
        # Use the actual Python interpreter in wrappers even when python3 is mocked.
        wrapper = self.root / "command-wrapper"
        wrapper.write_text("#!" + sys.executable + "\n" + FAKES.read_text())
        wrapper.chmod(0o755)
        for name in ("sudo", "docker", "nginx", "apt", "apt-get", "git", "npm", "python3",
                     "curl", "wget", "systemctl"):
            (self.bin / name).symlink_to(wrapper)
        for directory in ("fs/etc/systemd/system", "fs/usr/local/bin", "fs/opt"):
            (self.root / directory).mkdir(parents=True)
        self.env = dict(os.environ, PATH=str(self.bin) + ":" + os.environ["PATH"],
                        CCC_TEST_ROOT=str(self.root), TMPDIR=str(self.root))

    def save_state(self):
        (self.root / "state.json").write_text(json.dumps(self.state))

    def run_function(self, name, *args, success=True, cwd=None, standalone=True, sourced=False):
        self.save_state()
        if name == "upgrade" or not standalone:
            command = ["bash", str(self.definitions), name, *args]
        else:
            # Exercise exactly what gets copied to the other server, in a fresh Bash.
            script = self.root / (name + ".sh")
            with script.open("w") as output:
                subprocess.run(["bash", str(self.definitions), name, "--declare"], stdout=output, check=True)
            if sourced:
                command = ["bash", "-c", 'source "$1"; shift; "$@"', "test", str(script), name, *args]
            else:
                command = ["bash", str(script), *args]
        # The fake sudo is the filesystem boundary. Never exercise admin commands as real root.
        if self.run_as:
            for path in (self.root, *self.root.rglob("*")):
                os.chown(path, self.run_as["user"], self.run_as["group"], follow_symlinks=False)
        result = subprocess.run(command, **self.run_as,
                                cwd=cwd or self.root, env=self.env, input="y\n", text=True,
                                capture_output=True, timeout=30)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def calls(self, command=None):
        path = self.root / "calls.jsonl"
        rows = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
        return [row for row in rows if command is None or row["command"] == command]

    def setup_certificate(self, old=True, www=False):
        ssl = self.root / "fs/var/ssl"
        ssl.mkdir(parents=True)
        for target in ("example.com.key", "account.key"):
            shutil.copy(self.crypto_root / "old.key", ssl / target)
        if old:
            shutil.copy(self.crypto_root / ("www_old.crt" if www else "old.crt"),
                        ssl / "example.com.fullchain.crt")
        shutil.copy(self.crypto_root / ("www_new.crt" if www else "new.crt"), self.root / "issued.crt")
        return ssl / "example.com.fullchain.crt"

    def assert_no_acme_temp(self):
        self.assertEqual(list((self.root / "fs/var/ssl").glob(".acme-*")), [])

    def test_standalone_and_toolkit_cron_entries_can_run(self):
        self.setup_certificate()
        for standalone in (True, False):
            self.run_function("create_ssl", "example.com", standalone=standalone)
            cron = (self.root / "crontab").read_text().strip()
            job = cron.split(" * * * ", 1)[1]
            result = subprocess.run(["/bin/sh", "-c", job], env=self.env, cwd=self.root,
                                    **self.run_as, capture_output=True, text=True, timeout=30)
            self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))

    def test_sourced_certificate_function_requests_a_fixed_renewal_entry(self):
        self.setup_certificate()
        result = self.run_function("create_ssl", "example.com", sourced=True)
        self.assertIn("自动续期", result.stdout)
        self.assertFalse((self.root / "crontab").exists())

    def test_existing_database_containers_preserve_password(self):
        self.state["containers"] = ["mysql1", "postgres1"]
        for function, filename in (("deploy_mysql", "MYSQL_ROOT_PASSWORD.txt"),
                                   ("deploy_postgres", "PGSQL_ROOT_PASSWORD.txt")):
            with self.subTest(function=function):
                path = self.root / filename
                path.write_text("original-password\n")
                self.run_function(function, success=False)
                self.assertEqual(path.read_text(), "original-password\n")
        self.assertFalse(any(call["args"][0] == "run" for call in self.calls("docker")))

    def test_run_failure_preserves_existing_password(self):
        self.state["run_failure"] = True
        for function, filename in (("deploy_mysql", "MYSQL_ROOT_PASSWORD.txt"),
                                   ("deploy_postgres", "PGSQL_ROOT_PASSWORD.txt")):
            path = self.root / filename
            path.write_text("original-password\n")
            self.run_function(function, success=False)
            self.assertEqual(path.read_text(), "original-password\n")
        self.assertFalse(any(call["args"][0] == "exec" for call in self.calls("docker")))

    def test_first_run_failure_preserves_new_password_for_retry(self):
        self.state["run_failure"] = True
        self.run_function("deploy_postgres", success=False)
        password = (self.root / "PGSQL_ROOT_PASSWORD.txt").read_text()
        self.assertEqual(list(self.root.glob("*.tmp.*")), [])
        self.state.update(run_failure=False, volumes=["postgre-data"])
        self.run_function("deploy_postgres")
        self.assertEqual((self.root / "PGSQL_ROOT_PASSWORD.txt").read_text(), password)

    def test_existing_volume_requires_saved_password(self):
        self.state["volumes"] = ["mysql-data", "postgre-data"]
        for function in ("deploy_mysql", "deploy_postgres"):
            self.run_function(function, success=False)
        self.assertFalse(any(call["args"][0] == "run" for call in self.calls("docker")))

    def test_new_database_saves_matching_private_password(self):
        self.run_function("deploy_postgres")
        password_file = self.root / "PGSQL_ROOT_PASSWORD.txt"
        self.assertEqual(password_file.stat().st_mode & 0o777, 0o600)
        runs = [call["args"] for call in self.calls("docker") if call["args"][0] == "run"]
        self.assertIn("POSTGRES_PASSWORD=" + password_file.read_text().strip(), runs[0])

    def test_existing_volume_reuses_password(self):
        self.state["volumes"] = ["postgre-data"]
        (self.root / "PGSQL_ROOT_PASSWORD.txt").write_text("original-password\n")
        self.run_function("deploy_postgres")
        run = next(call["args"] for call in self.calls("docker") if call["args"][0] == "run")
        self.assertIn("POSTGRES_PASSWORD=original-password", run)

    def test_gitea_does_not_replace_existing_container(self):
        self.state["containers"] = ["gitea1"]
        self.run_function("deploy_gitea", success=False)
        self.assertEqual(self.calls("install"), [])

    def test_gitea_persists_both_rootless_directories(self):
        self.run_function("deploy_gitea")
        run = next(call["args"] for call in self.calls("docker") if call["args"][0] == "run")
        self.assertIn("/opt/gitea/data:/var/lib/gitea", run)
        self.assertIn("/opt/gitea/config:/etc/gitea", run)
        self.assertTrue((self.root / "fs/opt/gitea/data").is_dir())

    def test_screego_uses_local_proxy_and_private_owner_credentials(self):
        self.env.pop("SCREEGO_PASSWORD", None)
        result = self.run_function("deploy_screego", "share.example.com")
        run = next(call["args"] for call in self.calls("docker") if call["args"][0] == "run")
        self.assertEqual(run[run.index("--network") + 1], "host")
        for arg in ("SCREEGO_EXTERNAL_IP=dns:share.example.com", "SCREEGO_AUTH_MODE=all",
                    "SCREEGO_SERVER_ADDRESS=127.0.0.1:5050", "SCREEGO_TRUST_PROXY_HEADERS=true",
                    "SCREEGO_TURN_PORT_RANGE=50000:50200", "SCREEGO_USERS_FILE=/users",
                    "/opt/screego/users:/users:ro"):
            self.assertIn(arg, run)
        self.assertIn("create_proxy share.example.com 5050", result.stdout)
        directory = self.root / "fs/opt/screego"
        password = (directory / "password").read_text().strip()
        self.assertEqual(password, "123qweQ!")
        self.assertIn("公开的默认密码", result.stderr)
        self.assertEqual((directory / "password").stat().st_mode & 0o777, 0o600)
        self.assertRegex((directory / "users").read_text(), r"^admin:\$2b\$12\$.{53}$")
        self.assertNotIn(password, result.stdout + result.stderr + str(self.calls()))

    def test_screego_reuses_credentials_after_failure_and_checks_health(self):
        self.env["SCREEGO_PASSWORD"] = "custom pass!$"
        self.state["run_failure"] = True
        self.run_function("deploy_screego", "share.example.com", success=False)
        self.assertEqual(self.calls("curl"), [])
        directory = self.root / "fs/opt/screego"
        before = {path.name: path.read_bytes() for path in directory.iterdir()}
        self.assertEqual(before["password"], b"custom pass!$\n")
        del self.env["SCREEGO_PASSWORD"]
        self.state.update(run_failure=False, health_response="<html>Another service</html>")
        result = self.run_function("deploy_screego", "share.example.com", "5051", success=False, standalone=False)
        self.assertEqual(self.calls("curl")[-1]["args"][-1], "http://127.0.0.1:5051/health")
        self.assertNotIn("已启动", result.stdout)
        self.assertEqual(before, {path.name: path.read_bytes() for path in directory.iterdir()})
        self.assertNotIn(before["password"].decode().strip(), (self.root / "toolkit.log").read_text())

    def test_screego_rejects_passwords_that_would_be_truncated(self):
        for password in ("first\nsecond", "first\rsecond", "密" * 25):
            self.env["SCREEGO_PASSWORD"] = password
            self.run_function("deploy_screego", "share.example.com", success=False)
        self.assertFalse((self.root / "fs/opt/screego").exists())
        self.assertFalse(any(call["args"][0] == "run" for call in self.calls("docker")))

    def test_screego_failed_credential_install_leaves_no_password_behind(self):
        self.state["sudo_fail_command"] = "install"
        self.run_function("deploy_screego", "share.example.com", success=False)
        self.assertEqual(list((self.root / "fs/opt").iterdir()), [])
        self.assertFalse(any(call["args"][0] == "run" for call in self.calls("docker")))

    def test_screego_rejects_bad_arguments_and_preserves_existing_container(self):
        self.run_function("deploy_screego", "--help")
        for args in ((), ("https://example.com",), ("example.com", "3478"),
                     ("example.com", "0"), ("example.com", "65536"), ("example.com", "80:80")):
            self.run_function("deploy_screego", *args, success=False)
        self.assertEqual(self.calls("docker"), [])
        self.state["containers"] = ["screego1"]
        self.run_function("deploy_screego", "example.com", success=False)
        self.assertEqual([call["args"][0] for call in self.calls("docker")], ["info", "container"])
        self.assertFalse((self.root / "fs/opt/screego").exists())

    def test_download_failure_never_executes_acme_or_replaces_certificate(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        self.state["download_failure"] = True
        self.run_function("create_ssl", "example.com", success=False)
        self.assertFalse((self.root / "acme.executed").exists())
        self.assertEqual(cert.read_bytes(), before)
        self.assertFalse((self.root / "crontab").exists())
        self.assert_no_acme_temp()

    def test_failed_issuance_with_valid_output_preserves_old_certificate(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        self.env["CCC_ACME_FAILURE"] = "1"
        self.run_function("create_ssl", "example.com", success=False)
        self.assertTrue((self.root / "acme.executed").exists())
        self.assertEqual(cert.read_bytes(), before)
        self.assert_no_acme_temp()

    def test_bad_certificate_preserves_old_certificate(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        (self.root / "issued.crt").write_text("not a certificate\n")
        self.run_function("create_ssl", "example.com", success=False)
        self.assertEqual(cert.read_bytes(), before)
        self.assert_no_acme_temp()

    def test_unparseable_previous_certificate_can_be_replaced(self):
        cert = self.setup_certificate()
        cert.write_text("damaged certificate\n")
        self.run_function("create_ssl", "example.com")
        self.assertEqual(cert.read_bytes(), (self.root / "issued.crt").read_bytes() + b"\n")
        self.assert_no_acme_temp()

    def test_wrong_certificate_hostname_is_rejected(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        subprocess.run(["openssl", "req", "-x509", "-key", str(cert.parent / "example.com.key"),
                        "-subj", "/CN=wrong.example.com", "-days", "90",
                        "-addext", "subjectAltName=DNS:wrong.example.com",
                        "-out", str(self.root / "issued.crt")], check=True, capture_output=True)
        self.run_function("create_ssl", "example.com", success=False)
        self.assertEqual(cert.read_bytes(), before)

    def test_wrong_certificate_key_is_rejected(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", str(self.root / "other.key"), "-subj", "/CN=example.com",
                        "-addext", "subjectAltName=DNS:example.com", "-days", "90",
                        "-out", str(self.root / "issued.crt")], check=True, capture_output=True)
        self.run_function("create_ssl", "example.com", success=False)
        self.assertEqual(cert.read_bytes(), before)

    def test_reload_failure_restores_old_certificate(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        self.state["nginx_reload_failure"] = True
        self.run_function("create_ssl", "example.com", success=False)
        self.assertEqual(cert.read_bytes(), before)
        self.assertFalse((self.root / "crontab").exists())
        self.assert_no_acme_temp()

    def test_first_issue_validation_failure_removes_unloaded_certificate(self):
        cert = self.setup_certificate(old=False)
        self.state["nginx_test_failure"] = True
        self.run_function("create_ssl", "example.com", success=False)
        self.assertFalse(cert.exists())

    def test_successful_renewal_reloads_and_preserves_existing_cron_jobs(self):
        cert = self.setup_certificate()
        (self.root / "crontab").write_text("0 1 * * * existing-backup\n")
        self.run_function("create_ssl", "example.com")
        self.assertEqual(cert.read_bytes(), (self.root / "issued.crt").read_bytes() + b"\n")
        self.assertIn("existing-backup", (self.root / "crontab").read_text())
        self.assertEqual((self.root / "crontab").read_text().count("create_ssl example.com"), 1)
        self.assertTrue(any(call["args"] == ["exec", "nginx1", "nginx", "-s", "reload"]
                            for call in self.calls("docker")))
        self.assertTrue(any(call["args"][0] == "req" for call in self.calls("openssl")))
        self.assert_no_acme_temp()

    def test_first_issue_creates_private_keys_and_only_one_cron_job(self):
        # Keep the domain key to match the local fixture, but exercise account creation.
        cert = self.setup_certificate(old=False)
        (cert.parent / "account.key").unlink()
        self.run_function("create_ssl", "example.com")
        self.assertEqual((cert.parent / "account.key").stat().st_mode & 0o777, 0o600)
        self.run_function("create_ssl", "example.com")
        self.assertEqual((self.root / "crontab").read_text().count("create_ssl example.com"), 1)
        self.assert_no_acme_temp()

    def test_cron_read_error_does_not_replace_existing_jobs(self):
        self.setup_certificate()
        (self.root / "crontab").write_text("existing-job\n")
        self.state["cron_read_failure"] = True
        self.run_function("create_ssl", "example.com", success=False)
        self.assertEqual((self.root / "crontab").read_text(), "existing-job\n")

    def test_valid_certificate_cron_check_is_quiet(self):
        cert = self.setup_certificate()
        shutil.copy(self.root / "issued.crt", cert)
        self.env["CRON_EXECUTION"] = "1"
        result = self.run_function("create_ssl", "example.com")
        self.assertEqual(result.stdout, "")
        self.assertEqual(self.calls("wget"), [])

    def test_host_nginx_renewal(self):
        self.setup_certificate()
        self.state["nginx_backend"] = "host"
        self.run_function("create_ssl", "example.com")
        self.assertEqual([call["args"] for call in self.calls("nginx")], [["-t"], ["-s", "reload"]])

    def test_www_arguments_are_validated_before_side_effects(self):
        long_domain = ".".join(["a" * 63] * 3 + ["b" * 60])
        for function, middle in (("create_ssl", ()), ("create_proxy", ("8000",))):
            for domain, options in (("example.com", ("--unknown",)),
                                    ("example.com", ("--www", "extra")),
                                    ("www.example.com", ("--www",)),
                                    ("WWW.example.com", ("--www",)),
                                    (long_domain, ("--www",)),
                                    ("../example.com", ()), ("example..com", ())):
                with self.subTest(function=function, domain=domain, options=options):
                    self.run_function(function, domain, *middle, *options, success=False)
        self.assertEqual(self.calls(), [])
        self.assertFalse((self.root / "example.com.conf").exists())

    def test_www_certificate_upgrades_cron_and_preserves_names_without_flag(self):
        cert = self.setup_certificate()
        shutil.copy(self.crypto_root / "www_new.crt", self.root / "issued.crt")
        other_jobs = ("0 1 * * * existing-backup\n"
                      "15 3 * * * CRON_EXECUTION=1 bash /old.sh create_ssl other.example.com\n"
                      "15 3 * * * CRON_EXECUTION=1 bash /old.sh create_ssl myexample.com\n")
        (self.root / "crontab").write_text(
            other_jobs + "15 3 * * * CRON_EXECUTION=1 bash /old.sh create_ssl example.com\n"
            "15 3 * * * CRON_EXECUTION=1 bash /with\\ space.sh create_ssl example.com --www\n")
        self.run_function("create_ssl", "example.com", "--www")
        cron = (self.root / "crontab").read_text()
        self.assertIn(other_jobs, cron)
        self.assertEqual(cron.count(" create_ssl example.com"), 1)
        self.assertIn(" create_ssl example.com --www # ccc:ssl example.com\n", cron)
        self.assertEqual(cert.read_bytes(), (self.root / "issued.crt").read_bytes() + b"\n")
        self.run_function("create_ssl", "example.com")
        self.assertEqual((self.root / "crontab").read_text(), cron)
        csr = subprocess.check_output(["openssl", "req", "-in", str(cert.parent / "example.com.csr"),
                                       "-text", "-noout"], text=True)
        self.assertIn("DNS:example.com, DNS:www.example.com", csr)
        self.assert_no_acme_temp()

    def test_www_issuance_requires_both_names_and_preserves_old_certificate(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        for fixture in ("new.crt", "www_only.crt"):
            with self.subTest(fixture=fixture):
                shutil.copy(self.crypto_root / fixture, self.root / "issued.crt")
                self.run_function("create_ssl", "example.com", "--www", success=False)
                self.assertEqual(cert.read_bytes(), before)
                self.assertFalse((self.root / "crontab").exists())
                self.assert_no_acme_temp()

    def test_cron_adds_www_even_when_primary_certificate_is_fresh(self):
        cert = self.setup_certificate()
        shutil.copy(self.crypto_root / "new.crt", cert)
        shutil.copy(self.crypto_root / "www_new.crt", self.root / "issued.crt")
        self.env["CRON_EXECUTION"] = "1"
        self.run_function("create_ssl", "example.com", "--www")
        self.assertEqual(len(self.calls("wget")), 1)
        self.assertEqual(cert.read_bytes(), (self.root / "issued.crt").read_bytes() + b"\n")
        result = self.run_function("create_ssl", "example.com", "--www")
        self.assertEqual(result.stdout, "")
        self.assertEqual(len(self.calls("wget")), 1)

    def test_cron_checks_primary_name_before_skipping_renewal(self):
        cert = self.setup_certificate()
        shutil.copy(self.crypto_root / "www_only.crt", cert)
        shutil.copy(self.crypto_root / "www_new.crt", self.root / "issued.crt")
        self.env["CRON_EXECUTION"] = "1"
        self.run_function("create_ssl", "example.com")
        self.assertEqual(len(self.calls("wget")), 1)
        self.assertEqual(cert.read_bytes(), (self.root / "issued.crt").read_bytes() + b"\n")

    def test_expired_www_certificate_retains_both_names_on_renewal(self):
        cert = self.setup_certificate(www=True)
        shutil.copy(self.crypto_root / "www_expired.crt", cert)
        self.env["CRON_EXECUTION"] = "1"
        self.run_function("create_ssl", "example.com")
        requests = [call["args"] for call in self.calls("openssl") if call["args"][0] == "req"]
        self.assertIn("subjectAltName=DNS:example.com,DNS:www.example.com", requests[0])
        self.assertIn("create_ssl example.com --www", (self.root / "crontab").read_text())

    def test_www_reload_failure_preserves_certificate_and_cron(self):
        cert = self.setup_certificate()
        before = cert.read_bytes()
        shutil.copy(self.crypto_root / "www_new.crt", self.root / "issued.crt")
        cron = "15 3 * * * CRON_EXECUTION=1 bash /old.sh create_ssl example.com\n"
        (self.root / "crontab").write_text(cron)
        self.state["nginx_reload_failure"] = True
        self.run_function("create_ssl", "example.com", "--www", success=False)
        self.assertEqual(cert.read_bytes(), before)
        self.assertEqual((self.root / "crontab").read_text(), cron)

    def proxy_config(self):
        directory = self.root / "fs/etc/nginx/conf.d"
        directory.mkdir(parents=True, exist_ok=True)
        return directory / "example.com.conf"

    def nginx_calls(self):
        return [call["args"] if call["command"] == "nginx" else call["args"][3:]
                for call in self.calls()
                if call["command"] == "nginx" or
                (call["command"] == "docker" and call["args"][:3] == ["exec", "nginx1", "nginx"])]

    def test_proxy_validation_failure_restores_contents_and_permissions(self):
        config = self.proxy_config()
        original = b"# existing HTTPS site configuration\n"
        for backend, cwd in (("host", self.root), ("docker", self.root),
                             ("docker", config.parent)):
            with self.subTest(backend=backend, cwd=cwd):
                config.write_bytes(original)
                config.chmod(0o640)
                self.state["nginx_backend"] = backend
                self.state["nginx_test_failure_backend"] = backend
                self.run_function("create_proxy", "example.com", "8000", success=False, cwd=cwd)
                self.assertEqual(config.read_bytes(), original)
                self.assertEqual(config.stat().st_mode & 0o777, 0o640)
        self.assertNotIn(["-s", "reload"], self.nginx_calls())

    def test_proxy_first_creation_validation_failure_removes_config(self):
        config = self.proxy_config()
        for backend in ("host", "docker"):
            with self.subTest(backend=backend):
                self.state["nginx_backend"] = backend
                self.state["nginx_test_failure_backend"] = backend
                self.run_function("create_proxy", "example.com", "8000", success=False)
                self.assertFalse(config.exists())
        self.assertNotIn(["-s", "reload"], self.nginx_calls())

    def test_proxy_validates_all_backends_before_reloading(self):
        config = self.proxy_config()
        self.run_function("create_proxy", "example.com", "https://upstream.example:8443")
        self.assertIn("proxy_pass https://upstream.example:8443;", config.read_text())
        self.assertEqual(self.nginx_calls(), [["-t"], ["-t"], ["-s", "reload"], ["-s", "reload"]])

    def test_enable_https_supports_ipv6_and_legacy_templates_idempotently(self):
        config = self.proxy_config()
        self.setup_certificate()
        self.run_function("create_proxy", "example.com", "8000")
        template = config.read_text()
        redirect_block = ("        # if ($scheme = http ) {\n"
                          "        #     return 301 https://$host$request_uri;\n"
                          "        # }\n")
        acme_location = template[template.index("    location /.well-known/acme-challenge/ {"):
                                 template.index("    location / {")]
        for legacy in (False, True):
            for enabled in (False, True):
                with self.subTest(legacy=legacy, enabled=enabled):
                    contents = template
                    if legacy:
                        contents = contents.replace("# ccc:proxy example.com\n", "")
                        contents = contents.replace("    # listen [::]:443 ssl;\n", "")
                        # Old templates placed the redirect above the TLS settings.
                        contents = contents.replace(redirect_block + "\n", "")
                        contents = contents.replace("    # SSL/TLS 配置\n",
                                                    redirect_block.replace("        #", "    #") +
                                                    "\n    # SSL/TLS 配置\n")
                    if enabled:
                        contents = contents.replace("# listen 443 ssl;", "listen 443 ssl;")
                        contents = contents.replace("# ssl_", "ssl_")
                        contents = contents.replace("# if ($scheme", "if ($scheme")
                        contents = contents.replace("#     return 301", "    return 301")
                        contents = contents.replace("# }", "}")
                    config.write_text(contents)
                    self.run_function("enable_https", "example.com")
                    first = config.read_text()
                    self.run_function("enable_https", "example.com")
                    self.assertEqual(config.read_text(), first)
                    lines = [line.strip() for line in first.splitlines()]
                    self.assertEqual(lines.count("listen 443 ssl;"), 1)
                    self.assertEqual(lines.count("listen [::]:443 ssl;"), 1)
                    self.assertEqual(lines.count("return 301 https://$host$request_uri;"), 1)
                    self.assertGreater(first.index("if ($scheme = http ) {"),
                                       first.index("    location / {"))
                    self.assertIn(acme_location, first)

    def test_enable_https_no_redirect_disables_and_default_reenables_redirect(self):
        config = self.proxy_config()
        self.setup_certificate()
        self.run_function("create_proxy", "example.com", "8000")
        template = config.read_text()
        for backend in ("host", "docker"):
            with self.subTest(backend=backend):
                self.state["nginx_backend"] = backend
                config.write_text(template)
                self.run_function("enable_https", "example.com", "--no-redirect")
                disabled = config.read_text()
                lines = [line.strip() for line in disabled.splitlines()]
                self.assertIn("listen 443 ssl;", lines)
                self.assertIn("listen [::]:443 ssl;", lines)
                self.assertNotIn("return 301 https://$host$request_uri;", lines)
                self.assertIn("#     return 301 https://$host$request_uri;", lines)
                self.run_function("enable_https", "example.com", "--no-redirect")
                self.assertEqual(config.read_text(), disabled)
                self.run_function("enable_https", "example.com")
                self.assertIn("return 301 https://$host$request_uri;",
                              [line.strip() for line in config.read_text().splitlines()])
                self.run_function("enable_https", "example.com", "--no-redirect")
                self.assertEqual(config.read_text(), disabled)

    def test_enable_https_rejects_unsupported_options_before_changing_config(self):
        config = self.proxy_config()
        original = "# existing site\n"
        config.write_text(original)
        for args in (("--redirect",), ("--unknown",), ("--no-redirect", "extra")):
            with self.subTest(args=args):
                self.run_function("enable_https", "example.com", *args, success=False)
                self.assertEqual(config.read_text(), original)
        self.assertEqual(self.calls(), [])

    def test_enable_https_rejects_incomplete_redirect_block_without_changes(self):
        config = self.proxy_config()
        self.setup_certificate()
        self.run_function("create_proxy", "example.com", "8000")
        original = config.read_text().replace("        # }\n", "")
        calls = self.nginx_calls()
        for args in ((), ("--no-redirect",)):
            with self.subTest(args=args):
                config.write_text(original)
                self.run_function("enable_https", "example.com", *args, success=False)
                self.assertEqual(config.read_text(), original)
        self.assertEqual(self.nginx_calls(), calls)

    def test_enable_https_validation_failure_restores_legacy_template(self):
        config = self.proxy_config()
        self.setup_certificate()
        self.run_function("create_proxy", "example.com", "8000")
        original = config.read_text().replace("    # listen [::]:443 ssl;\n", "")
        config.write_text(original)
        self.state["nginx_test_failure"] = True
        self.run_function("enable_https", "example.com", success=False)
        self.assertEqual(config.read_text(), original)

    def test_www_proxy_and_https_modes_are_idempotent(self):
        config = self.proxy_config()
        self.setup_certificate(www=True)
        self.run_function("create_proxy", "example.com", "https://upstream.example:8443", "--www")
        main, alias = config.read_text().split("# ccc:www example.com\n")
        self.assertIn("proxy_pass https://upstream.example:8443;", main)
        self.assertIn("proxy_set_header Host upstream.example:8443;", main)
        self.assertNotIn("proxy_pass", alias)
        self.assertIn("return 301 http://example.com$request_uri;", alias)
        acme = "    location /.well-known/acme-challenge/ {\n" + alias.split(
            "    location /.well-known/acme-challenge/ {\n")[1].split("\n    location / {")[0]
        self.assertIn(acme, main)
        for backend in ("host", "docker"):
            self.state["nginx_backend"] = backend
            for options in ((), ("--no-redirect",), ()):
                with self.subTest(backend=backend, options=options):
                    self.run_function("enable_https", "example.com", *options)
                    first = config.read_text()
                    self.run_function("enable_https", "example.com", *options)
                    self.assertEqual(config.read_text(), first)
                    main, alias = first.split("# ccc:www example.com\n")
                    for block in (main, alias):
                        self.assertIn(acme, block)
                        lines = [line.strip() for line in block.splitlines()]
                        self.assertEqual(lines.count("listen 443 ssl;"), 1)
                        self.assertEqual(lines.count("listen [::]:443 ssl;"), 1)
                    scheme = "$scheme" if options else "https"
                    self.assertIn("return 301 " + scheme + "://example.com$request_uri;", alias)
                    self.assertNotIn("if ($scheme", alias)
                    self.assertEqual("return 301 https://$host$request_uri;" in
                                     [line.strip() for line in main.splitlines()], not options)

    def test_www_https_rejects_single_name_certificate_without_changing_config(self):
        config = self.proxy_config()
        cert = self.setup_certificate()
        self.run_function("create_proxy", "example.com", "8000", "--www")
        # Indented managed comments must not bypass the www certificate check.
        config.write_text(config.read_text().replace("# ccc:www", "    # ccc:www"))
        original = config.read_bytes()
        calls = self.nginx_calls()
        for fixture in ("new.crt", "www_only.crt", "www_expired.crt"):
            with self.subTest(fixture=fixture):
                shutil.copy(self.crypto_root / fixture, cert)
                self.run_function("enable_https", "example.com", success=False)
                self.assertEqual(config.read_bytes(), original)
                self.assertEqual(self.nginx_calls(), calls)
        self.assertEqual(list(config.parent.glob("*.bak.*")), [])

    def test_www_https_rejects_unrecognized_or_incomplete_templates(self):
        config = self.proxy_config()
        self.setup_certificate(www=True)
        self.run_function("create_proxy", "example.com", "8000", "--www")
        original = config.read_text()
        malformed = (
            original.replace("# ccc:www example.com\n", ""),
            original.replace("# ccc:proxy example.com\n", ""),
            original.replace("server_name www.example.com;", "server_name unrelated.example.com;"),
            original.replace("return 301 http://example.com$request_uri;", "return 302 /;"),
            original.replace("    location / {\n        return 301 http://example.com$request_uri;\n    }",
                             "    return 301 http://example.com$request_uri;\n    location / {\n    }"),
            original.replace("alias /var/www/challenges/example.com/;", "alias /different/;"),
            original + "server {\n    listen 8080;\n}\n",
        )
        calls = self.nginx_calls()
        for contents in malformed:
            with self.subTest(contents=contents):
                config.write_text(contents)
                self.run_function("enable_https", "example.com", success=False)
                self.assertEqual(config.read_text(), contents)
                self.assertEqual(self.nginx_calls(), calls)

    def test_www_https_validation_and_reload_failure_restore_both_blocks(self):
        config = self.proxy_config()
        self.setup_certificate(www=True)
        self.run_function("create_proxy", "example.com", "8000", "--www")
        original = config.read_bytes()
        config.chmod(0o640)
        for failure in ("nginx_test_failure", "nginx_reload_failure"):
            self.state = {failure: True}
            self.run_function("enable_https", "example.com", success=False)
            self.assertEqual(config.read_bytes(), original)
            self.assertEqual(config.stat().st_mode & 0o777, 0o640)

    @unittest.skipUnless(shutil.which("nginx"), "real Nginx is required for HTTP/TLS integration")
    def test_www_redirects_and_acme_with_real_nginx(self):
        class Upstream(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write((self.headers["Host"] + self.path).encode())

            def log_message(self, *args):
                pass

        upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(upstream.server_close)
        self.addCleanup(thread.join, 5)
        self.addCleanup(upstream.shutdown)
        with socket.socket() as http_listener, socket.socket() as tls_listener:
            http_listener.bind(("127.0.0.1", 0))
            tls_listener.bind(("127.0.0.1", 0))
            http_port = http_listener.getsockname()[1]
            https_port = tls_listener.getsockname()[1]
        config = self.proxy_config()
        cert = self.setup_certificate(www=True)
        self.run_function("create_proxy", "example.com", str(upstream.server_port), "--www")
        challenge = self.root / "fs/var/www/challenges/example.com"
        challenge.mkdir(parents=True)
        (challenge / "token").write_text("acme-token")
        # The real worker keeps the test user, including in root-run containers.
        nginx_config = self.root / "nginx.conf"
        prefix = ("daemon off; master_process off;\npid " + str(self.root / "nginx.pid") + ";\n"
                  "error_log stderr;\nevents {}\nhttp {\naccess_log off;\n")
        for name in ("client_body", "proxy", "fastcgi", "uwsgi", "scgi"):
            prefix += name + "_temp_path " + str(self.root / (name + "-temp")) + ";\n"

        def request(host, path, tls=False):
            connection = http.client.HTTPConnection("127.0.0.1", http_port, timeout=3)
            if tls:
                # Verify the fixture CA and hostname, including SNI, using a local socket.
                context = ssl.create_default_context(cafile=str(cert))
                connection.sock = context.wrap_socket(
                    socket.create_connection(("127.0.0.1", https_port), timeout=3),
                    server_hostname=host)
            try:
                connection.request("GET", path, headers={"Host": host})
                response = connection.getresponse()
                return response.status, response.getheader("Location"), response.read().decode()
            finally:
                connection.close()

        for mode in ("http", "https", "no-redirect"):
            with self.subTest(mode=mode):
                if mode != "http":
                    options = ("--no-redirect",) if mode == "no-redirect" else ()
                    self.run_function("enable_https", "example.com", *options)
                contents = config.read_text()
                contents = re.sub(r"listen\s+80;", "listen 127.0.0.1:" + str(http_port) + ";", contents)
                contents = contents.replace("[::]:80;", "[::]:" + str(http_port) + ";")
                contents = contents.replace("listen 443 ssl;", "listen 127.0.0.1:" + str(https_port) + " ssl;")
                contents = contents.replace("[::]:443 ssl;", "[::]:" + str(https_port) + " ssl;")
                contents = contents.replace("/var/ssl/", str(cert.parent) + "/")
                contents = contents.replace("/var/www/challenges/", str(challenge.parent) + "/")
                contents = re.sub(r"access_log .*;", "access_log off;", contents)
                contents = re.sub(r"error_log .*;", "error_log stderr;", contents)
                nginx_config.write_text(prefix + contents + "\n}\n")
                with tempfile.TemporaryFile() as errors:
                    process = subprocess.Popen([shutil.which("nginx"), "-p", str(self.root),
                                                "-c", str(nginx_config)], stdout=errors, stderr=errors)
                    try:
                        for _ in range(100):
                            if process.poll() is not None:
                                errors.seek(0)
                                self.fail(errors.read().decode())
                            try:
                                with socket.create_connection(("127.0.0.1", http_port), timeout=0.1):
                                    break
                            except OSError:
                                time.sleep(0.02)
                        else:
                            self.fail("Nginx did not start listening")
                        for tls in ((False,) if mode == "http" else (False, True)):
                            scheme = "https" if tls or mode == "https" else "http"
                            status, location, _ = request("www.example.com", "/a%20b?x=1&y=2", tls)
                            self.assertEqual((status, location),
                                             (301, scheme + "://example.com/a%20b?x=1&y=2"))
                            for host in ("example.com", "www.example.com"):
                                self.assertEqual(request(host, "/.well-known/acme-challenge/token", tls),
                                                 (200, None, "acme-token"))
                                self.assertEqual(request(host, "/.well-known/acme-challenge/missing", tls)[0], 404)
                            status, location, body = request("example.com", "/main?x=1", tls)
                            if mode == "https" and not tls:
                                self.assertEqual((status, location), (301, "https://example.com/main?x=1"))
                            else:
                                self.assertEqual((status, location, body), (200, None, "example.com/main?x=1"))
                    finally:
                        process.terminate()
                        try:
                            process.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait(timeout=5)

    def test_build_preserves_local_source_and_same_named_working_directory(self):
        source = self.root / "local source/app"
        checkout = self.root / "app"
        for directory in (source, checkout):
            directory.mkdir(parents=True)
            (directory / "uncommitted.txt").write_text("preserve me\n")
        self.state["containers"] = ["app1"]
        self.run_function("docker_build_run", str(source), "8080:80")
        for directory in (source, checkout):
            self.assertEqual((directory / "uncommitted.txt").read_text(), "preserve me\n")
        operations = [call["args"][0] for call in self.calls() if call["command"] in ("git", "docker")]
        self.assertEqual(operations, ["clone", "build", "container", "rm", "run", "exec"])
        self.assertEqual(list(self.root.glob("ccc-build.*")), [])

    def test_build_clone_failure_preserves_old_deployment(self):
        self.state.update(containers=["app1"], fail_stage="git:clone")
        self.run_function("docker_build_run", "https://example.com/app.git", "8080:80", success=False)
        self.assertEqual(self.calls("docker"), [])
        self.assertEqual(list(self.root.glob("ccc-build.*")), [])

    def test_build_failure_preserves_old_deployment(self):
        self.state.update(containers=["app1"], build_failure=True)
        self.run_function("docker_build_run", "https://example.com/app.git", "8080:80", success=False)
        self.assertEqual([call["args"][0] for call in self.calls("docker")], ["build"])
        self.assertEqual(list(self.root.glob("ccc-build.*")), [])

    def test_build_refuses_invalid_names_before_cloning_or_deleting(self):
        for url in (".", "..", "/", "https://example.com/..git", "--option"):
            with self.subTest(url=url):
                self.run_function("docker_build_run", url, "8080:80", success=False)
        self.assertEqual(self.calls("git"), [])
        self.assertEqual(self.calls("docker"), [])

    def test_build_stops_when_old_container_cannot_be_removed(self):
        self.state.update(containers=["app1"], container_remove_failure=True)
        self.run_function("docker_build_run", "https://example.com/app.git", "8080:80", success=False)
        self.assertFalse(any(call["args"][0] == "run" for call in self.calls("docker")))
        self.assertEqual(list(self.root.glob("ccc-build.*")), [])

    def test_application_setup_stops_after_dependency_failure(self):
        self.state.update(execute_container=True, fail_stage="apt-get:install")
        command = 'printf started > "$CCC_TEST_ROOT/app.started"'
        for function in ("deploy_python_app", "deploy_node_app"):
            self.run_function(function, "https://example.com/app.git", "8000", command, success=False)
        self.assertFalse((self.root / "app.started").exists())
        self.assertEqual(self.calls("git"), [])

    def test_application_setup_stops_after_clone_failure(self):
        self.state.update(execute_container=True, fail_stage="git:clone")
        command = 'printf started > "$CCC_TEST_ROOT/app.started"'
        for function in ("deploy_python_app", "deploy_node_app"):
            self.run_function(function, "https://example.com/app.git", "8000", command, success=False)
        self.assertFalse((self.root / "app.started").exists())
        self.assertEqual(self.calls("npm"), [])

    def test_application_setup_success_runs_application(self):
        self.state["execute_container"] = True
        command = 'printf started > "$CCC_TEST_ROOT/app.started"'
        for function in ("deploy_python_app", "deploy_node_app"):
            self.run_function(function, "https://example.com/app.git", "8000", command)
            self.assertEqual((self.root / "app.started").read_text(), "started")
            (self.root / "app.started").unlink()

    def test_debian_setup_stops_on_package_index_failure(self):
        self.state.update(execute_container=True, fail_stage="apt-get:update")
        self.run_function("deploy_debian", success=False)
        self.assertEqual([call["args"] for call in self.calls("apt-get")], [["update"]])

    def test_php_installer_executes_inside_container(self):
        self.state["execute_container"] = True
        self.run_function("deploy_php_app", "test-php", "8080")
        self.assertEqual((self.root / "installer.scope").read_text(), "container")

    def test_php_download_failure_does_not_execute_installer(self):
        self.state.update(execute_container=True, download_failure=True)
        self.run_function("deploy_php_app", "test-php", "8080", success=False)
        self.assertFalse((self.root / "installer.scope").exists())

    def test_redis_password_delimiters_remain_one_argument(self):
        password = "pass:with, separators!"
        self.run_function("deploy_redis_commander", "8081", "redis1", "6379", password)
        run = next(call["args"] for call in self.calls("docker") if call["args"][0] == "run")
        self.assertIn("REDIS_PASSWORD=" + password, run)
        self.assertIn("REDIS_HOST=redis1", run)
        self.assertFalse(any(arg.startswith("REDIS_HOSTS=") for arg in run))

    def test_database_domain_rejects_path_and_sql_injection(self):
        (self.root / "MYSQL_ROOT_PASSWORD.txt").write_text("original-password\n")
        for domain in ("../outside", "site'; DROP DATABASE mysql; --", "a" * 62 + ".com"):
            self.run_function("create_database", domain, success=False)
        self.assertEqual(list(self.root.glob("*.sql")), [])

    def test_host_installers_write_configs_and_start_services_via_sudo(self):
        for function, config, service in (
            ("install_aria2", "fs/etc/aria2/aria2.conf", "aria2c"),
            ("install_frps", "fs/usr/local/bin/frp/frps.ini", "frps"),
            ("install_gost", "fs/etc/gost/config.json", "gost"),
        ):
            with self.subTest(function=function):
                self.run_function(function)
                self.assertTrue((self.root / config).is_file())
                self.assertTrue((self.root / ("fs/etc/systemd/system/" + service + ".service")).is_file())
                calls = [call for call in self.calls("systemctl") if service in call["args"]]
                self.assertEqual(len(calls), 2)
                self.assertTrue(all(call["elevated"] for call in calls))

    def test_host_download_failure_does_not_start_services(self):
        self.state["download_failure"] = True
        for function in ("install_aria2", "install_frps", "install_gost"):
            self.run_function(function, success=False)
        self.assertEqual(self.calls("systemctl"), [])

    def test_gost_config_write_failure_stops_service_setup(self):
        self.state["sudo_fail_command"] = "tee"
        self.run_function("install_gost", success=False)
        self.assertEqual(self.calls("systemctl"), [])

    def test_systeminfo_reports_distribution_without_installing_packages(self):
        self.state["download_failure"] = True
        result = self.run_function("systeminfo")
        self.assertIn("PRETTY_NAME=", result.stdout)
        self.assertFalse(self.calls("apt") or self.calls("apt-get"))

    def prepare_protected_script(self):
        protected = self.root / "protected"
        protected.mkdir()
        script = protected / "ccc.sh"
        self.definitions.rename(script)
        self.definitions = script
        protected.chmod(0o555)
        return script

    def test_upgrade_user_script_preserves_mode_and_ownership(self):
        self.definitions.chmod(0o750)
        original = self.definitions.stat()
        self.run_function("upgrade")
        updated = self.definitions.stat()
        self.assertEqual(self.definitions.read_text(), "#!/bin/bash\nprintf 'updated\\n'\n")
        self.assertEqual((updated.st_uid, updated.st_gid, updated.st_mode & 0o777),
                         (original.st_uid, original.st_gid, 0o750))
        self.assertEqual(list(self.root.glob("*.new.*")), [])

    @unittest.skipIf(os.geteuid() == 0, "Requires an ordinary user's directory permissions")
    def test_upgrade_protected_directory_uses_sudo(self):
        script = self.prepare_protected_script()
        result = self.run_function("upgrade")
        self.assertIn("脚本更新成功", result.stdout)
        self.assertIn("updated", script.read_text())
        self.assertEqual(len(self.calls("mv")), 1)
        self.assertTrue(self.calls("mv")[0]["elevated"])
        self.assertEqual(list(script.parent.glob("*.new.*")), [])

    @unittest.skipIf(os.geteuid() == 0, "Requires an ordinary user's directory permissions")
    def test_upgrade_replace_failure_preserves_original_and_reports_failure(self):
        script = self.prepare_protected_script()
        before = script.read_bytes()
        self.state["sudo_fail_command"] = "mv"
        result = self.run_function("upgrade", success=False)
        self.assertEqual(script.read_bytes(), before)
        self.assertNotIn("脚本更新成功", result.stdout)
        self.assertEqual(list(script.parent.glob("*.new.*")), [])

    def test_upgrade_rejects_invalid_download(self):
        self.state["upgrade_payload"] = "if then\n"
        before = self.definitions.read_bytes()
        result = self.run_function("upgrade", success=False)
        self.assertEqual(self.definitions.read_bytes(), before)
        self.assertNotIn("脚本更新成功", result.stdout)


if __name__ == "__main__":
    unittest.main()
