"""AWS CLI credential_process for the isolated Aurora test only."""
import json
import os
import subprocess
from pathlib import Path

root = Path(os.environ["ORM_EMULATOR_TMP"])
env = dict(os.environ, AWS_CONFIG_FILE=os.devnull,
           AWS_SHARED_CREDENTIALS_FILE=str(root / "19297/emulator_credentials"))
env.pop("AWS_PROFILE", None)
session = json.loads(subprocess.check_output([
    "aws", "--endpoint-url", "https://127.0.0.1:19297", "sts",
    "get-session-token", "--duration-seconds", "3600", "--output", "json",
], env=env))["Credentials"]
with (root / "sessions").open("a") as log:
    log.write(session["AccessKeyId"] + "\n")
print(json.dumps(dict(session, Version=1)))
