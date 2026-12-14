"""Write Finder settings on the writable image so its background alias follows the volume."""
import sys
from pathlib import Path

SIZE = (560, 332)
ITEMS = {"HeyType.app": (138, 178), "Applications": (422, 178)}
BACKGROUND = ".background.tiff"
TITLE_BAR = 28


def icon_preferences(background_alias):
    # Finder can ignore the entire icon view without these RGB defaults,
    # even when the background is an image.
    return {
        "viewOptionsVersion": 1, "arrangeBy": "none", "backgroundType": 2,
        "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
        "backgroundImageAlias": background_alias, "iconSize": 112.0, "textSize": 14.0,
        "gridOffsetX": 0.0, "gridOffsetY": 0.0, "gridSpacing": 100.0,
        "scrollPositionX": 0.0, "scrollPositionY": 0.0, "labelOnBottom": True,
        "showItemInfo": False, "showIconPreview": False,
    }


def write_layout(folder):
    from ds_store import DSStore
    from mac_alias import Alias

    folder = folder.resolve()
    if not folder.is_mount() or not (folder / BACKGROUND).is_file():
        raise ValueError("Layout requires the mounted staging image and its background")
    alias = Alias.for_file(str(folder / BACKGROUND))
    # Do not embed the build machine's temporary directory in the distribution.
    alias.volume.posix_path = b"/Volumes/HeyType"
    alias.target.folder_name = b"HeyType"
    width, height = SIZE
    with DSStore.open(str(folder / ".DS_Store"), "w+") as store:
        store["."]["vSrn"] = ("long", 1)
        store["."]["icvl"] = ("type", b"icnv")
        store["."]["bwsp"] = {
            "ShowToolbar": False, "ShowStatusBar": False, "ShowSidebar": False,
            "ShowPathbar": False, "ShowTabView": False, "ContainerShowSidebar": False,
            "PreviewPaneVisibility": False, "SidebarWidth": 0,
            "WindowBounds": "{{160, 130}, {%d, %d}}" % (width, height + TITLE_BAR),
        }
        store["."]["icvp"] = icon_preferences(alias.to_bytes())
        for name, position in ITEMS.items():
            store[name]["Iloc"] = position


def verify(folder):
    from ds_store import DSStore
    from mac_alias import Alias

    def require(condition, message):
        if not condition:
            raise ValueError(message)

    require((folder / "HeyType.app/Contents/Info.plist").is_file(), "Missing app")
    require((folder / "Applications").is_symlink() and
            (folder / "Applications").readlink() == Path("/Applications"), "Invalid drop target")
    require((folder / BACKGROUND).stat().st_size > 0, "Missing instructions")
    with DSStore.open(str(folder / ".DS_Store"), "r") as store:
        prefs = store["."]["icvp"]
        window = store["."]["bwsp"]
        require(not window["ShowToolbar"] and window["WindowBounds"].endswith("{%d, %d}}" % (SIZE[0], SIZE[1] + TITLE_BAR)),
                "Incorrect window")
        require(prefs["arrangeBy"] == "none" and prefs["backgroundType"] == 2, "Missing icon layout")
        require(prefs["iconSize"] == 112 and all("backgroundColor" + channel in prefs
                for channel in ("Red", "Green", "Blue")), "Incomplete Finder view preferences")
        alias = Alias.from_bytes(prefs["backgroundImageAlias"])
        require(alias.target.filename == BACKGROUND and alias.volume.name == "HeyType"
                and alias.target.cnid == (folder / BACKGROUND).stat().st_ino, "Stale background alias")
        for name, position in ITEMS.items():
            require(store[name]["Iloc"] == position, "Incorrect position for " + name)


if __name__ == "__main__":
    if sys.argv[1] == "dimensions":
        print(*SIZE, ITEMS["HeyType.app"][1])
    elif sys.argv[1] == "write":
        write_layout(Path(sys.argv[2]))
        verify(Path(sys.argv[2]))
    elif sys.argv[1] == "verify":
        verify(Path(sys.argv[2]))
    else:
        sys.exit("Expected dimensions, write or verify")
