# FAF Vault: соответствие правилам и порядок публикации

Источники правил:

- [Vault license](https://content.faforever.com/tos/vault-license.html) — условия загрузки на серверы FAF;
- [Vault Rules](https://wiki.faforever.com/en/Development/Vault/Rules) — обязательные правила;
- [Vault Guidelines](https://wiki.faforever.com/en/Development/Vault/Guidelines) — рекомендации по качеству;
- [`lua/MODS.LUA`](https://github.com/FAForever/fa/blob/develop/lua/MODS.LUA) — официальная документация полей `mod_info.lua`.

Опыт апдейтов и загрузки заимствован из репозитория
[`IntenceResearching/Campaign-AI-Overhaul`](https://github.com/IntenceResearching/Campaign-AI-Overhaul)
(документы `VAULTDESC1.0-TEST.md` и `UIDPERRELEASE1.0-TEST.md`): их v40-v42 не могли
загрузиться в Vault с постоянным uid (`A mod with UID ... already exists`), а v43
прошла с новым uid; загрузка идёт **папкой**, а не ZIP.

## 1. Соответствие правилам — что в `mod_info.lua`

| Требование правил | Как выполнено |
| --- | --- |
| Контент под FAF vault license или более свободной (Rules) | Загрузка на серверы FAF сама предоставляет vault license по ToS (раздел A); поле `copyright` указывает это явно и сохраняет оригинальные копирайты хукнутых FAF/GPG-файлов |
| Название и описание не вводят в заблуждение и описывают содержимое (Guidelines) | `description` (v17 → v18, 1 179 знаков) — короткое «что это / как пользоваться»: Draw тянет зону, Staff назначает инженеров (или домен сам набирает до трёх), дальше зона сама ремонтирует и перестраивает внутри себя; перечислений «чего нет» в описании нет |
| Без версий в названии (Rules) | `name = "Supreme Commander Domain"` — без версии; версия только в целочисленном `version` |
| AI generated/assisted content видимо раскрыт (Rules) | В `description` явный блок «AI disclosure: …» с ролью ИИ (код, тесты, документация) и человека (правила, игровые логи, проверка) |
| Полная атрибуция авторов и включённого контента (Rules) | `author = "MacJoystick"` (FAF-аккаунт, владелец загрузки; с v17 — также в `copyright`); в `description` attribution: оригинальная работа, credit публичным Coop AI engineer-staff заметкам как источнику идей; хукнутые FAF/GPG-файлы — под своими копирайтами (Gas Powered Games / Forged Alliance Forever) |
| Право распоряжаться контентом (Legal) | Код мода оригинальный; из чужих модов ничего не копируется, бинарные файлы базовой игры не включаются (Guidelines про mods), только Lua-хуки и документация |
| Вредоносный/нелегальный контент (Rules) | Отсутствует: только Lua-код, документация и тесты |

Поля `url`/`github` необязательны; используется `github` со ссылкой на репозиторий —
клиент показывает его в менеджере модов.

## 2. Правила апдейтов и загрузки (применены к этому моду)

1. **Каждая версия в Vault — новый `uid`.** `MODS.LUA`: «Every new version of a mod
   should get a new GUID»; сервер отклоняет повторную загрузку с уже занятым uid.
   Схема этого мода: `supreme_commander_domain_<version>`
   (v12 → `supreme_commander_domain_12`, v13 → `supreme_commander_domain_13`, …).
2. **`name` между версиями не меняется** — по нему клиент считает версии одним модом;
   версия меняется только в поле `version` (целое число, только вверх).
3. **Самопоиск по uid — по префиксу.** Пять hook-файлов (`SimCallbacks`, `UserSync`,
   `worldview`, `gamemain`, `misckeyactions`) ищут `supreme_commander_domain`
   префиксом (`uid:sub(1, #prefix)`), поэтому следующий релиз меняет **только**
   `mod_info.lua` (uid и version), а код не трогается. Точное сравнение uid
   сломало бы мод при каждой смене uid — это урок UIDPERRELEASE1.0.
4. **Загрузка — папкой, не ZIP.** Клиент сам читает `mod_info.lua` из корня
   папки `faf-base-domains/` и пакует архив при загрузке. ZIP в репозитории —
   артефакт для тестов и SHA-контроля, не средство публикации.
5. Перед установкой новой версии удалять старую папку `faf-base-domains`:
   клиент различает версии по uid и может показывать их отдельными модами.

## 3. Порядок релиза

1. Правки кода/описания; `version` +1; `uid = "supreme_commander_domain_<version>"`.
2. `python3 -m pip install -r tests/requirements.txt && python3 -m unittest discover -s tests -v` —
   все тесты проходят.
3. Пересобрать ZIP для репозитория, зафиксировать SHA-256 в `README.md` и `PLAN.md`.
4. Загрузить папку `faf-base-domains/` через FAF-клиент (Mods → Upload).

## 3a. Что Vault обновляет, а что берёт только при первой загрузке

Проверено по исходникам бэкенда `FAForever/faf-java-api`
(`src/main/java/com/faforever/api/mod/ModService.java`, метод `store`):

```java
Mod mod = modRepository.findOneByDisplayName(modInfo.getName())
  .orElse(new Mod()
    .setAuthor(modInfo.getAuthor())   // <-- только при создании записи
    .setDisplayName(modInfo.getName())
    .setUploader(uploader) ...);
...
mod.setRepositoryUrl(repositoryUrl);  // обновляется каждым релизом
mod.addVersion(modVersion);           // description/version/uid живут в mod_version
```

Отсюда практические следствия:

| Поле | Поведение при загрузке новой версии |
| --- | --- |
| `description`, `version`, `uid`, `icon`, `type` | перезаписываются каждой загрузкой (это поля `mod_version`) |
| `name` | идентификатор мода: по нему клиент считает версии одним модом |
| `author` | **фиксируется навсегда при создании записи**; правка `author` в `mod_info.lua` на страницу Vault не влияет |
| `github` (`repositoryUrl`) | обновляется каждой загрузкой |
| `copyright`/лицензия | только через сервер (смена на менее свободную запрещена) |

Поэтому «Authored by» на странице Vault у v17/v18 всё ещё показывал старое
значение `PrivateStuff`: это поле было записано при **первой** загрузке v16, когда
в `mod_info.lua` стоял плейсхолдер. Варианты исправления:

1. попросить модерацию Vault (Discord FAF) поправить поле `mod.author` — одна
   правка записи, история/отзывы/UID-версии сохраняются; **рекомендуется**;
2. загрузить мод под новым `name` — создастся новая запись с правильным `author`,
   но потеряются текущая страница, статистика и отзывы;
3. `PATCH /data/mod/{id}` своим токеном (Elide), если API разрешит владельцу
   менять это поле — не гарантируется.

## 3b. Релиз v20 (2026-12-12)

`uid = supreme_commander_domain_20`, `version = 20`. Каждый релиз требует нового
uid (Vault сопоставляет мод по uid, а не по имени), поэтому архив v20 загружается
как новая версия страницы #20520. `author` после первой загрузки не меняется
(Vault пишет только первого автора) — поле остаётся `MacJoystick`.
`description` — 1483 символа (лимит страницы ≈1500), в нём больше нет упоминания
кнопки Staff и добавлены E5/E6: снос владельцем не перестраивается, очередь
фабрики возвращается.

## 3c. Релиз v21 (2026-12-12)

`uid = supreme_commander_domain_21`, `version = 21` — новый uid обязателен на каждый релиз. `description` 1465 символов, добавлены три режима отображения (кнопка View) и отсутствие лимита доменов; `author` не трогали (Vault фиксирует первого автора).

## 3d. Релиз v22 (2026-12-12)

`uid = supreme_commander_domain_22`, `version = 22`. Описание переписано под новый визуал (стиль HUD и подсветка под курсором), 1355 символов, лимит соблюдён; `author` не менялся.

## 3e. Релиз v23 (2026-12-12)

`uid = supreme_commander_domain_23`, `version = 23`. В описание добавлена строка о том, что противник не видит зоны (скрытие на уровне UI; в Sim данные реплицируются), длина в лимите; `author` не менялся.

## 4. Открытые вопросы

- Название содержит «Supreme Commander» — это описание мода для игры, для которой он
  сделан; сторонних логотипов, ассетов и текстов игры в моде нет. Если модерация
  Vault сочтёт название проблемным — переименование делается только вместе со
  сменой `name` до первой загрузки (после публикации `name` менять нельзя).
- Лицензия по умолчанию — FAF vault license (предоставляется при загрузке). Если
  позже решим отдать собственный код под MIT (как форк в Campaign-AI-Overhaul) —
  достаточно поменять поле `copyright` и добавить `LICENSE` в репозиторий.
