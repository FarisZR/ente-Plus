"""Entrypoint for a dedicated, local Immich library and an Ente CLI vault."""
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

STATE = Path("/state")
IMMICH = "http://immich-server:2283"
KEY = STATE / "worker.key"
VAULT = STATE / "vault.key"
ADMIN = STATE / "admin.json"
MODEL = os.environ.get("FACE_MODEL", "antelopev2")
# The app can only read this model. It knows Ente's themes and your searches
# in the same model's terms.
SCENE_MODEL = "ViT-SO400M-16-SigLIP2-384__webli"
SCENES = os.environ.get("SCENES", "on") != "off"
PERMISSIONS = ["asset.read", "face.read", "person.read", "library.read", "library.update", "queue.read"]


class LocalOnly(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def api(path, body=None, token=None, method=None, key=None):
    headers = {"content-type": "application/json"}
    if key:
        headers["x-api-key"] = key
    if token:
        headers["authorization"] = "Bearer " + token
    data = json.dumps(body).encode() if body is not None else None
    req = Request(IMMICH + "/api/" + path, data=data, headers=headers, method=method)
    with build_opener(ProxyHandler({}), LocalOnly()).open(req, timeout=30) as resp:
        return json.loads(resp.read() or "null")


def wait_ready():
    for _ in range(90):
        try:
            if api("server/ping")["res"] == "pong":
                return
        except (URLError, TimeoutError, ConnectionError):
            pass
        time.sleep(2)
    raise RuntimeError("Immich did not become ready in three minutes")


def write_secret(path, value):
    with path.open("x", encoding="utf-8") as file:
        file.write(value)
        file.flush()
        os.fsync(file.fileno())


def provision():
    if MODEL not in ("antelopev2", "buffalo_l", "buffalo_m", "buffalo_s"):
        raise ValueError("unsupported Immich face model")
    if KEY.exists():
        if not VAULT.exists() or not ADMIN.exists():
            raise RuntimeError("incomplete private state, restore the worker volume")
        return
    wait_ready()
    if not ADMIN.exists():
        write_secret(ADMIN, json.dumps({
            "email": "worker-" + secrets.token_hex(12) + "@example.org",
            "password": secrets.token_urlsafe(36),
        }))
    account = json.loads(ADMIN.read_text())
    # Only the randomly generated local administrator can initialize this
    # installation. Never take over, or configure, a user's existing Immich.
    try:
        api("auth/admin-sign-up", {**account, "name": "Ente Plus"})
    except HTTPError as error:
        if error.code not in (400, 403, 409):
            raise
    user = api("auth/login", account)
    token = user["accessToken"]
    try:
        if not user["isAdmin"]:
            raise RuntimeError("need a fresh, dedicated Immich instance")
        libraries = api("libraries", token=token)
        if not libraries:
            api("libraries", {"name": "Ente", "ownerId": user["userId"],
                              "importPaths": ["/library"]}, token)
        elif (len(libraries) != 1 or libraries[0]["importPaths"] != ["/library"]
              or libraries[0]["ownerId"] != user["userId"]):
            raise RuntimeError("unexpected external library, refusing to continue")
        config = api("system-config", token=token)
        ml = config["machineLearning"]
        ml["enabled"] = True
        ml["facialRecognition"].update(enabled=True, modelName=MODEL,
                                      minScore=0.7, maxDistance=0.42, minFaces=3)
        ml["ocr"]["enabled"] = False
        # Set up with every start, see configure_scenes.
        ml["clip"]["enabled"] = False
        for queue in ("thumbnailGeneration", "metadataExtraction", "faceDetection"):
            config["job"][queue]["concurrency"] = 1
        config["image"]["preview"]["size"] = 1080
        config["trash"]["days"] = 1
        api("system-config", config, token, "PUT")
        if not VAULT.exists():
            write_secret(VAULT, subprocess.check_output(
                ["ente", "vault", "key", "generate"], text=True).strip())
        key = api("api-keys", {"name": "Ente Plus", "permissions": PERMISSIONS}, token)
        write_secret(KEY, key["secret"])
        print("Private Immich library ready using", MODEL)
    finally:
        api("auth/logout", {}, token)


def require_setup():
    if not KEY.exists() or not VAULT.exists():
        raise RuntimeError("run the worker setup command first")
    os.environ["ENTE_CLI_VAULT_KEY"] = VAULT.read_text().strip()


def configure_scenes():
    """Also reaches a library from before scenes, or one that had them off."""
    wait_ready()
    token = api("auth/login", json.loads(ADMIN.read_text()))["accessToken"]
    try:
        config = api("system-config", token=token)
        clip = config["machineLearning"]["clip"]
        search = config["job"]["smartSearch"]
        wanted = {"enabled": SCENES, "modelName": SCENE_MODEL if SCENES else clip["modelName"]}
        if {**clip, **wanted} != clip or search["concurrency"] != 1:
            clip.update(wanted)
            search["concurrency"] = 1
            api("system-config", config, token, "PUT")
        if SCENES:
            # Only photos without a result. Immich gives up on them when it is
            # interrupted or still downloading the model.
            try:
                api("jobs/smartSearch", {"command": "start", "force": False}, token, "PUT")
            except HTTPError as error:
                if error.code != 400:  # Already running
                    raise
    finally:
        api("auth/logout", {}, token)


def batch_capacity():
    maximum = int(os.environ.get("WORKER_BATCH_SIZE", "1000"))
    reserve = int(os.environ.get("WORKER_MIN_FREE_GIB", "5"))
    if maximum < 1 or reserve < 0:
        raise ValueError("use a positive batch size and a nonnegative disk reserve")
    if reserve == 0:
        return maximum
    # Monitor both locations if previews are bind-mounted on another disk.
    # This is headroom for the preview and its derivatives, not a hard quota.
    free = min(shutil.disk_usage(path).free for path in (STATE, "/library"))
    available = free - reserve * 1024**3
    return min(maximum, max(0, available // (4 * 1024**2)))


def sync(args, publish_only=False):
    batch = 0 if publish_only else batch_capacity()
    command = ["ente", "photos", "immich", "--library", "/library",
               "--url", IMMICH, "--api-key-file", str(KEY), "--no-input",
               "--jobs", os.environ.get("WORKER_JOBS", "2"),
               "--batch-size", str(batch),
               "--face-reader", *(["--scenes"] if SCENES else []), "--json", *args]
    result = subprocess.run(command, stdout=subprocess.PIPE, text=True)
    if result.stdout:
        print(result.stdout.strip())
    if result.returncode:
        return result.returncode, {}
    report = json.loads(result.stdout)
    if not publish_only and not batch and report["remaining"]:
        print("Low disk space. Preview downloads paused to preserve the disk reserve.",
              file=sys.stderr)
        return 2, report
    return 0, report


def wait_for_index(interval):
    # Poll the private queue, without making Ente re-read an entire account
    # every few seconds. Still reconcile removals on the normal interval.
    relevant = {"library", "metadataExtraction", "thumbnailGeneration",
                "faceDetection", "facialRecognition"}
    deadline = time.monotonic() + interval
    key = KEY.read_text().strip()
    while time.monotonic() < deadline:
        time.sleep(5)
        try:
            queues = api("queues", key=key)
        except (URLError, TimeoutError, ConnectionError):
            return
        if not any(queue["name"] in relevant and
                   any(queue["statistics"][field] for field in ("waiting", "active", "delayed"))
                   for queue in queues):
            return


def main():
    os.umask(0o077)
    cmd, *args = sys.argv[1:] or ["run"]
    if cmd == "setup":
        if not os.environ.get("ENTE_ENDPOINT"):
            raise ValueError("set ENTE_ENDPOINT to the URL of your Ente Museum API")
        provision()
        require_setup()
        os.execvp("ente", ["ente", "account", "login", "--app", "photos",
                           "--host", os.environ["ENTE_ENDPOINT"], *args])
    require_setup()
    if cmd == "sync":
        return sync(args)[0]
    if cmd in ("export", "restore"):
        os.execvp("ente", ["ente", "photos", "enhanced-people", cmd, *args])
    if cmd != "run" or args:
        raise ValueError("expected setup, sync, export, restore or run")
    interval = max(60, int(os.environ.get("SYNC_SECONDS", "300")))
    configure_scenes()
    run(interval)


def retry_scenes():
    try:
        configure_scenes()
    except (URLError, TimeoutError, ConnectionError, RuntimeError) as error:
        print("Could not ask Immich for the missing scenes:", error, file=sys.stderr)


def run(interval):
    publish_only = False
    asked = 0, 0
    while True:
        status, report = sync([], publish_only)
        if status:
            print("Sync unsuccessful, retrying after the polling interval", file=sys.stderr)
            # A failed publication must not prevent a new batch or removals
            # from being reconciled on the next scheduled pass.
            publish_only = False
            time.sleep(interval)
        elif report["pendingJobs"]:
            # Bound the backlog. Publish a completed batch before queuing the
            # next, so a large library starts showing people during import.
            publish_only = True
            wait_for_index(interval)
        elif report["waitingForImmich"]:
            # A missing mount or a scan that returned no assets could leave
            # the queue empty forever. Avoid rescanning Ente every five seconds.
            if publish_only:
                print("Incomplete scan, retaining the current index and retrying later",
                      file=sys.stderr)
                time.sleep(interval)
            else:
                wait_for_index(interval)
            publish_only = True
        else:
            publish_only = False
            if not report["remaining"]:
                missing = report["previews"] - report["scenes"] if SCENES else 0
                # A photo which Immich cannot read at all would otherwise keep
                # the model in memory forever.
                if missing and (missing != asked[0] or time.monotonic() - asked[1] > 3600):
                    asked = missing, time.monotonic()
                    retry_scenes()
                time.sleep(interval)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit("Ente Plus worker: " + str(error))
