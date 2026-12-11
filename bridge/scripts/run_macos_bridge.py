"""Load the private LAN tokens and run the installed macOS bridge."""

import os
import sys
from pathlib import Path

from mi_bridge.__main__ import main


if __name__ == "__main__":
    directory = Path(__file__).resolve().parent
    with (directory / "tokens.env").open() as token_file:
        for line in token_file:
            name, value = line.strip().split("=", 1)
            os.environ[name] = value
    arguments = sys.argv[1:] or ["run", "--pairing-info"]
    sys.argv = [sys.argv[0], "-c", str(directory / "config.toml"), *arguments]
    main()
