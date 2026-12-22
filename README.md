# X2Tools

ابزار منودار برای تنظیم دائمی DNS، میرور APT و MTU در سرورهای Ubuntu و Debian.

- **DNS:** ورود دستی IPv4 و IPv6 یا انتخاب DNS آماده
- **میرور APT:** تست سرعت دانلود از میرورهای ایرانی و خارجی و انتخاب بر اساس نتیجه
- **MTU:** انتخاب رابط شبکه و تغییر مقدار MTU

## اجرای یک‌خطی

```bash
(tmp=$(mktemp) && trap 'rm -f -- "$tmp"' EXIT && curl -fsSL 'https://raw.githubusercontent.com/AmiwrM/X2Tools/main/x2tools.py' -o "$tmp" && sudo python3 "$tmp")
```

به `curl`، `python3` و دسترسی `sudo` نیاز است. تغییر DNS و MTU برای شبکه‌های تحت مدیریت `systemd-networkd` است؛ گزینهٔ DNS به `systemd-resolved` هم نیاز دارد. تغییرات DNS و MTU را می‌توان فوری اعمال کرد یا برای ریستارت بعدی ذخیره کرد.
