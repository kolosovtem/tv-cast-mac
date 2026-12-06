# На телевизор

![скачиваний](https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fabacus.jasoncameron.dev%2Fget%2Fkolosovtem%2Ftv-cast-mac&query=%24.value&label=%D1%81%D0%BA%D0%B0%D1%87%D0%B8%D0%B2%D0%B0%D0%BD%D0%B8%D0%B9&color=2ea44f&cacheSeconds=3600)

<sub>Счётчик скачиваний: установщик анонимно прибавляет к нему 1, никаких данных о вас и вашем Mac не передаётся.</sub>

Бесплатное приложение для macOS, которое отправляет видео, фото, музыку и ссылки с Mac на телевизор. Apple TV не нужна.

Работает с телевизорами, которые понимают **DLNA** (Samsung, LG, Sony, Philips, Hisense, Xiaomi, TCL и многие другие) или **Chromecast** (Android TV, Google TV, Xiaomi, TCL, Haier, приставки Chromecast). Живёт в строке меню, полностью на русском, без рекламы внутри и без подписок.

## Установка

Откройте «Терминал» и вставьте одну команду:

```bash
curl -fsSL https://raw.githubusercontent.com/kolosovtem/tv-cast-mac/main/install.sh | bash
```

Команда скачает исходный код, соберёт приложение прямо на вашем Mac и положит его в «Программы». Если попросит установить инструменты разработчика, согласитесь и запустите команду ещё раз (или заранее выполните `xcode-select --install`).

Этой же командой приложение обновляется.

При первом запуске macOS спросит, можно ли приложению искать устройства в локальной сети. Нажмите «Разрешить», иначе телевизор не найдётся.

## Как пользоваться

1. Mac и телевизор должны быть в одной Wi-Fi сети, телевизор включён.
2. Нажмите значок телевизора в строке меню. Приложение само найдёт телевизоры, выберите свой.
3. Отправьте что угодно:
   - перетащите видео, фото, музыку или целую папку в окно приложения;
   - нажмите «Выбрать файлы…»;
   - вставьте ссылку на видеофайл (.mp4, .m3u8) и нажмите «Отправить»;
   - скопируйте файл в Finder или ссылку в браузере и нажмите «Из буфера обмена»;
   - в Finder: правый клик по файлу → «Открыть в программе» → «На телевизор».

Пауза, перемотка, громкость, следующий и предыдущий файл управляются прямо из строки меню. Несколько файлов или папка играют по очереди.

Язык интерфейса: русский или английский. По умолчанию как в системе, переключается в меню: правый клик по значку → Настройки → Язык / Language.

Ссылки на YouTube открываются в приложении YouTube на телевизоре, если телевизор это поддерживает (обычно Samsung и LG).

## Если телевизор не находится

- Проверьте, что Mac не подключён к гостевой сети или VPN.
- Samsung: включите «Обмен контентом» (AllShare) или «Подключение к внешним устройствам».
- LG: включите «LG Connect Apps» / «Share».
- Sony, Philips, Hisense: включите «Renderer» или «DLNA».
- Android TV и Google TV: Chromecast встроен, отдельно включать не нужно.
- Системные настройки → Конфиденциальность и безопасность → Локальная сеть: включите «На телевизор».
- Если включён брандмауэр macOS, разрешите входящие подключения для приложения: телевизор забирает файл с Mac.

## Какие форматы подходят

Лучше всего телевизоры понимают видео MP4 (H.264 или H.265), музыку MP3 и AAC. MKV и AVI играют многие, но не все. Фото (включая HEIC с iPhone) приложение само переводит в JPEG, чтобы их показал любой телевизор.

Mac не засыпает, пока идёт показ.

## Как устроено

- Поиск телевизоров: SSDP (DLNA/UPnP) и Bonjour (`_googlecast._tcp`).
- Файлы отдаёт встроенный HTTP-сервер с поддержкой перемотки (Range).
- DLNA: UPnP AVTransport и RenderingControl.
- Chromecast: протокол Cast v2 и стандартный медиаплеер Google.
- YouTube: протокол DIAL.
- Один файл `main.swift`, SwiftUI, без сторонних библиотек, работает на macOS 13 и новее, Apple Silicon и Intel.

## В планах

- Трансляция всего экрана Mac на телевизор.
- Слайд-шоу из фото.
- Перекодирование неподходящих видео на лету.

## Удаление

```bash
curl -fsSL https://raw.githubusercontent.com/kolosovtem/tv-cast-mac/main/uninstall.sh | bash
```

---

## English

**Cast to TV** is a free macOS menu-bar app that sends videos, photos, music and links from your Mac to your TV. No Apple TV needed.

It works with any TV that supports **DLNA** (Samsung, LG, Sony, Philips, Hisense, Xiaomi, TCL and many more) or **Chromecast** (Android TV, Google TV, Chromecast dongles). The interface is in English or Russian: it follows your system language and can be switched in the menu (right-click the icon → Settings → Language).

Install with one command in Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/kolosovtem/tv-cast-mac/main/install.sh | bash
```

On first launch, click «Allow» when macOS asks for local network access, otherwise the TV won't be found.

- Drop videos, photos, music or a whole folder into the window, or use «Choose files…».
- Paste a direct video link (.mp4, .m3u8). YouTube links open in the YouTube app on Samsung and LG TVs.
- iPhone HEIC photos are converted to JPEG automatically.
- Pause, seek, volume, next and previous right from the menu bar. Your Mac stays awake while casting.
- Requires macOS 13 or later, Apple Silicon or Intel. Free and open source (MIT).

Uninstall:

```bash
curl -fsSL https://raw.githubusercontent.com/kolosovtem/tv-cast-mac/main/uninstall.sh | bash
```

---

Разработано [produmano.kg](https://produmano.kg/).
Реклама: [Агентство Добрых Дел](https://dobroe.agency/) - маркетинг под ключ.
Сказать спасибо: [t.me/dobroeagency](https://t.me/dobroeagency)

Лицензия MIT.
