# T480sTouch

Lightweight native macOS Menu Bar driver for the Lenovo ThinkPad T480s built-in **ELAN USB Touchscreen (`04F3:2398`)** using `IOHIDManager` + `CGEvent`. No kexts or SIP changes required.

## Gestures (Windows Smart Scroll — Default)
- **1-finger swipe**: Smooth continuous scroll with momentum/inertia & rubber-band bounce (tap while gliding to stop without clicking)
- **1-finger tap / double-tap**: Left click / double click
- **1-finger smart drag**: Automatically drags window titlebars, sliders, scrollbars, tabs, and menu bar items
- **Tap-and-drag**: Quick tap then touch & drag to select text or drag files/elements anywhere *(or switch to Classic Mouse Drag in Menu Bar)*
- **1-finger hold (0.55s)** or **2-finger tap**: Right click
- **2-finger drag**: Smooth vertical & horizontal scroll
- **Auto-hide cursor**: Automatically hides the pointer while touching the screen and restores it instantly when moving the Trackpad, TrackPoint, or Mouse *(toggleable in Menu Bar)*

## Build & Run
```bash
chmod +x build.sh
./build.sh
open ~/Applications/T480sTouch.app
```

## Permissions
Enable **T480sTouch** under **System Settings → Privacy & Security**:
1. **Accessibility**
2. **Input Monitoring**
