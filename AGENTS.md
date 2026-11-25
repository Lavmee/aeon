# AGENTS.md

Заметки для агентов, которые работают в этом репозитории. Что такое cc-remote, как он
устроен и как им пользоваться, написано в [README.md](README.md); здесь — то, что нужно,
чтобы менять код и не сломать работающую установку.

## Из чего состоит

| Папка | Что это | Язык |
| --- | --- | --- |
| `proto/` | типы протокола `cc-remote/0` и NDJSON-фрейминг | Rust |
| `daemon/` | `cc-remoted`: сервер на Mac, iroh, запуск Claude, мост к моду | Rust |
| `mobile/` | Rust-ядро для iOS (uniffi) | Rust |
| `cli/` | терминальный клиент вместо телефона, для проверки | Rust |
| `ios/CCRemoteCore/` | Swift-пакет: протокол, соединение, `RemoteHost`, `RunChannel` | Swift |
| `ios/CCRemote/` | iOS-приложение (SwiftUI, iOS 26) | Swift |
| `mac/` | CC Remote — приложение в строке меню, запускает демон | Swift |
| `plugin/` | мод `cc-remote` для Claude Code: сессии, открытые на Mac | TypeScript |
| `scripts/` | сборка ядра для iOS и приложения для Mac, заглушка Claude | bash, Python |

Протокол живёт в трёх местах сразу: `proto/src/lib.rs`, `ios/CCRemoteCore/Sources/CCRemoteCore`
(`Request.swift`, `Response.swift`, `RunRequest.swift`, `Desktop.swift`) и `cli/`. Меняете
одно — меняйте все три. Новые поля — необязательные (`#[serde(default,
skip_serializing_if = "Option::is_none")]`): старый демон и старое приложение на телефоне
должны понимать новые.

## Сборка и проверки

```bash
cargo test --workspace                     # Rust: proto, daemon, cli
cargo clippy --workspace --all-targets
scripts/build-ios-core.sh                  # xcframework для CCRemoteCore (в .gitignore, собрать до iOS)
tsc -p plugin                              # мод: типы
claude plugin validate plugin              # мод: проверка движком
scripts/build-app.sh                       # dist/CC Remote.app (демон + приложение в строке меню)
```

Swift-ядро тестируется только на симуляторе: у xcframework нет среза для macOS, и
`swift test` не соберётся.

```bash
cd ios/CCRemoteCore && xcodebuild -scheme CCRemoteCore -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
cd ios/CCRemote && xcodebuild -project CCRemote.xcodeproj -scheme CCRemote -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

Перед тем как сказать «готово», соберите приложение без предупреждений в своих файлах и
прогоните `cargo test --workspace`, если трогали Rust.

## Чего не делать

- Не меняйте `DEVELOPMENT_TEAM` и `PRODUCT_BUNDLE_IDENTIFIER` в `project.pbxproj`: это
  подпись владельца.
- Не запускайте настоящий Claude ради проверки: это тратит лимиты владельца и пишет в его
  сессии. Для протокола и демона есть `scripts/fake-claude.py`.
- Не нажимайте «Стоп» и не пишите в чужие сессии в симуляторе: приложение там подключено к
  настоящему Mac.
- Лимиты подписки берутся только из событий самого Claude CLI (`rate_limit_event`), не из
  токенов и не из неофициальных API.

## Как изменения доходят до работающей установки

- `scripts/build-app.sh` собирает только `dist/CC Remote.app`. Работает копия в
  `/Applications/CC Remote.app`: демон `cc-remoted serve --exit-with-stdin` — её дочерний
  процесс. Изменение демона действует, только когда копию из `dist` положили в
  `/Applications` и перезапустили приложение.
- `osascript -e 'quit app "CC Remote"'` его не закрывает; закрывает `kill -TERM` процесса
  `CCRemoteMenu`, демон уходит вместе с ним. Потом `open "/Applications/CC Remote.app"`.
- Перед перезапуском проверьте, что у демона нет дочерних `claude`: запуски, начатые с
  телефона, оборвутся. Проверить, что работает новый демон, — по времени старта в `ps`.
- Мод читается прямо из `plugin/` (так он установлен через marketplace в корне репозитория).
  Правка мода действует в сессиях, открытых на Mac после неё.
- Приложение на телефоне хранит строки транскриптов в SQLite (`Shared/LocalStore.swift`).
  Если демон начинает отдавать строки иначе, поднимите `linesFormat`: кэш сбросится один раз.

Логи: демон — `~/Library/Logs/cc-remoted.log`, десктопный Claude — `~/Library/Logs/Claude/main.log`.

## Что важно знать о Claude на Mac

- Сессии, открытые в десктопном Claude или терминале, телефон ведёт через мод: сообщения,
  «Стоп» и разрешения идут через `bridge.sock`. Свой запуск (`claude -p --resume`) демон
  делает только для сессий, которые нигде не открыты.
- Вопросы Claude (`AskUserQuestion`) и план на утверждение (`ExitPlanMode`) десктоп
  показывает своей карточкой, и ответ хука `PermissionRequest` её не закрывает. Мод отвечает
  на них раньше, в `tool.call`: ответы на вопросы — результатом инструмента, «Доработать» —
  отказом. Начать по плану с телефона нельзя: выход из режима плана умеет только карточка
  на Mac.
- Инструменты `mcp__ccd_turn__*` — интерфейс самого десктопного приложения, а не шаги работы:
  `update_plan` ведёт список задач (на телефоне — план над полем и в панели сессии), `wrap_up`
  отмечает его выполненным. В группах шагов их не показываем.
- Транскрипты — `~/.claude/projects/<папка>/<сессия>.jsonl`. Записи пишутся по блоку, время
  у записи — когда блок закончился. Сообщения, отправленные во время хода, лежат как
  `attachment` с `queued_command`, а не как `user`.
- Демон облегчает строки для телефона (`daemon/src/light.rs`): убирает картинки, подписи
  размышлений, файлы из результатов правок, режет длинные тексты.

## iOS-приложение

- Чат — `ForeskoChatSDK` (`ChatView`). История только дописывается, сообщения меняются на
  месте; своё сообщение — `.custom(...)` с `Hashable`-значением, высота считается один раз на
  значение. Всё, что меняет высоту строки, должно быть в этом значении. Места под последней
  строкой у SDK нет: живое состояние Claude — последнее сообщение (`LiveStatus`).
- Макеты — в артефакте Claude Design «CC Remote», страница «Редизайн»
  (https://claude.ai/code/artifact/867bf919-ed13-42c0-b548-19c7ee8de14b). Цвета — в
  `Design/Palette.swift`, названия совпадают с CSS-переменными макета (`--ink2` →
  `inkSecondary`, `--surfaceHi` → `surfaceRaised`).
- Подводные камни iOS 26:
  - `.background(Color)` внутри карточки со скруглением скругляет и сам ребёнок; берите
    `.background(Rectangle().fill(...))`.
  - `scaleEffect` на `List` обрезает его по безопасной зоне: строки под нижней панелью
    пропадают.
  - Меню, открывающееся вверх, переворачивает порядок пунктов; держите `.menuOrder(.fixed)`.
- Чат лежит в шторке (`Sessions/SessionDrawer.swift`): слева выезжает список сессий, справа —
  панель открытой сессии (`Session/SessionPanel.swift`). Обе стороны — одно состояние
  `DrawerState` и один жест.
- Новые `.swift` файлы попадают в проект сами (synchronized groups), `project.pbxproj` трогать
  не нужно.

## Стиль

- Интерфейс по-русски, коротко и по-человечески: «Claude пока ничего не менял», а не
  «Изменения отсутствуют». Комментарии и имена в коде — по-английски.
- Комментарий объясняет, зачем код такой, полными фразами; не пересказывает, что он делает.
- Новые возможности проверяйте в симуляторе (iPhone 17 Pro) на настоящих данных, временные
  демо-флаги после проверки удаляйте.
