# Дизайн пакета `a2ui.el` — нативный A2UI-клиент для GNU Emacs

Дата: 2026-12-12
Статус: на review
Источник требований: `tz.md` (техническое задание)

## 1. Цель и объём

Пакет на Emacs Lisp для GNU Emacs 30.1+, который подключается напрямую к A2UI-серверам
по A2A (HTTP/SSE) и MCP (stdio / Streamable HTTP) и рендерит генеративные интерфейсы
в буфере Emacs. Без промежуточных серверов-обёрток, без сторонних ELPA/MELPA-пакетов.

Четыре слоя:

1. ядро протокола и Plugin API (`a2ui-core.el`);
2. каталог виджетов (`a2ui-widgets.el`);
3. транспорты (`a2ui-transport-a2a.el`, `a2ui-transport-mcp.el`);
4. точка входа и команды (`a2ui.el`).

В объём входят три диалекта протокола: **v0.8** (deprecated), **v0.9 / v0.9.1** (previous),
**v1.0** (current). Версии выбираются автоматически, без ручных переключателей режимов.

### Вне объёма

- Полный AG-UI run lifecycle. Поддерживается ровно то, что нужно для A2UI: отправка запуска
  (`threadId`/`runId`/`messages`/`forwardedProps`) и разбор `RUN_STARTED`, `RUN_FINISHED`,
  `RUN_ERROR` плюс доставка конвертов через `CUSTOM`-события и голый `data:` SSE. События
  `TEXT_MESSAGE_*`, `TOOL_CALL_*`, `STATE_SNAPSHOT`/`STATE_DELTA` и shared state — вне объёма.

  Поправка по факту приёмки: изначально отправка AG-UI считалась ненужной, и клиент умел только
  *принимать* `CUSTOM`. На реальном AG-UI-сервере (`POST /awp`) это давало `400` на JSON-RPC и
  пустой экран, поэтому отправка добавлена в объём (`a2ui-connect-agui`).

- Действия в AG-UI-режиме — реализованы и проверены на живом сервере. У AG-UI нет бокового канала
  для событий рендерера, поэтому `userAction`/`action` уходит в канонический слот
  `forwardedProps.a2uiAction.userAction` нового запуска в том же `threadId`
  (`a2ui-a2a-agui-action-request`), а `messages` остаётся пустым массивом: действие — не реплика
  диалога. Плоская форма `a2uiAction` — legacy-фолбэк сервера, клиент её не отправляет. Тело
  запроса — тот же `threadId`/`runId`/`messages`/`forwardedProps`, что и у обычного хода.

  Ловушка, найденная при этом: `json-serialize` возвращает **unibyte** строку UTF-8, и вложить её
  как JSON-значение нельзя — падает `json-value-p` на первом же не-ASCII символе. Для вложения есть
  `a2ui-json-embed`: он декодирует и делает строку multibyte.
- Воспроизведение медиа (`AudioPlayer`, `Video`), настоящие изображения в терминале.
- Push-notifications A2A, resubscribe, отмена задач.
- MCP Apps (`ui://` HTML-острова) — вне объёма, это не A2UI-нативный рендер.

## 2. Окружение (проверено на этой машине)

| Компонент | Состояние |
|---|---|
| GNU Emacs | **30.2** собран из исходников, `--prefix=$HOME/.local/emacs-30.2`, симлинк `/usr/local/bin/emacs`; `--without-x --without-native-compilation`; native JSON `t`, GnuTLS есть |
| Пакеты сборки | `libjansson-dev`, `libgnutls28-dev`, `libncurses-dev`, `texinfo`, `zlib1g-dev`, `libxml2-dev`, `libsqlite3-dev` установлены |
| curl | 8.5.0 |
| Python | 3.12.3, `uv` в `~/.local/bin` |
| Node | v24.15.0 |
| Java | отсутствует — Java-стенды недоступны |

`emacs` в apt Ubuntu 24.04 — 29.3, требованию «30.1+» не удовлетворяет; поэтому сборка
из исходников зафиксирована как способ установки целевой версии.

## 3. Расхождения с `tz.md` и принятые решения

Все пункты ниже проверены по спецификации, схемам и коду SDK, а не по памяти.

| # | В `tz.md` | Фактически | Решение |
|---|---|---|---|
| 1 | Версии «v0.8 / v0.10 / v1.0» | v0.10 не существует. `specification/versions.json`: v1.0 — current, v0.9.1 и v0.9 — previous, v0.8 — deprecated. Плоский формат узлов появился в **v0.9** | Поддерживаем v0.8 + v0.9/v0.9.1 + v1.0 |
| 2 | Стенд 1 — `specification/examples` | каталога нет (404). Есть `specification/v0_8/json`, `v0_9/json`, `v1_0/json`, `conformance/e2e/*.yaml` | Стенд 1 — официальные `sample.json` + `conformance/e2e/*.yaml` |
| 3 | MIME `application/json+a2ui` | канон теперь `application/a2ui+json`; старый помечен deprecated, но **реально приходит от серверов** (проверено: `metadata.mimeType = "application/json+a2ui"`) | Читаем оба, пишем канонический, старый — по настройке |
| 4 | `clientCapabilities` в `metadata`, extension `https://a2ui.org` | ключ — `a2uiClientCapabilities`, **версионно-ключеваный**: `{"v0.8": {...}}` / `{"v1.0": {...}}`; URI расширения — `https://a2ui.org/a2a-extension/a2ui/v0.8` | Реализуем версионно-ключеваную форму и версионированные URI |
| 5 | Не упомянут `X-A2A-Extensions` | **обязателен**: без него сервер пишет `A2UI extension is not active. Using text agent.` и отдаёт текст | Всегда отправляем заголовок с выбранной версией |
| 6 | `Badge`, `Progress`, `CodeBlock`, `usageHint: code` | в стандартных каталогах v0.8 и v1.0 таких компонентов нет; у `Text` enum `h1..h5, caption, body` (v0.8 `usageHint`, v0.9+ `variant`) | Реализуем как **расширения каталога** через Plugin API; `usageHint: code` → `CodeBlock` |
| 7 | `MultipleChoice` | в v0.8 — `MultipleChoice`, в v0.9+/v1.0 — `ChoicePicker` | Оба имени, один рендерер |
| 8 | `List.children` единый | v0.8 — `{explicitList \| template}`; v0.9+ — `{array \| object}` | Нормализуем в IR |
| 9 | `Button.action.context` | в **компоненте** — массив `{key, value}`; в wire-сообщении `userAction.context`/`action.context` — **объект** | Нормализуем на отправке |
| 10 | `createSurface` `catalogId` опционален | в v0.9 `required: [surfaceId, catalogId]`; опционален в v1.0 | Валидируем по версии, но не падаем: пустой catalogId = стандартный |
| 11 | `updateDataModel` | v0.8 — `contents: [{key, valueString\|valueNumber\|valueBoolean\|valueMap}]`; v0.9+ — `path` + `value`, отсутствие `value` = удаление ключа | Три формы → одна операция `set`/`delete` |
| 12 | `Slider` на `widget.el` | виджета `slider` в `wid-edit.el` **не существует** | Композит `[−] ▓▓░░ [＋]` из `push-button` + `editable-field` |
| 13 | Навигация в буфере | `special-mode` ставит `buffer-read-only t`, и вставка в `editable-field` падает (`buffer-read-only`) — проверено | Буфер writable, `read-only` только на «хроме» через text property |
| 14 | `a2ui-set-data-value (path value)` | неоднозначно при нескольких поверхностях | `(path value &optional surface)`; два аргумента работают как в ТЗ |
| 15 | Стенд 3/4 — ссылки на серверы | в ТЗ заменены заглушкой `https://github.com`; Java нет | Стенд 3 — `samples/community/mcp`; стенд 4 — scripted E2E-агент (v0.9.1/v1.0) |
| 16 | Стенд 2 — LLM-агент | `restaurant_finder` требует ключ. Ключ есть (`OPENAI_API_KEY` → `localhost:4000`), но `gemini-flash-latest` отдаёт 503/429, а `deepseek-flash` ломает Gemini-шим (`'<=' not supported between instances of 'int' and 'str'`) | Стенд 2 проходит до уровня A2A; LLM-прогон — опциональная цель с фиксацией в отчёте |

## 4. Архитектура

```
a2ui.el             команды: a2ui-connect-a2a, a2ui-connect-mcp, a2ui-render-file
                    фасад публичного API
   │
   ├── a2ui-core.el          нормализация версий → IR, FSM поверхностей,
   │                          data model (RFC 6901), реестр компонентов, действия
   │      │
   │      ├── a2ui-widgets.el   стандартный каталог + расширения
   │      └── a2ui-mode / рендеринг секций, дифф, фокус
   │
   ├── a2ui-transport-a2a.el   JSON-RPC 2.0 over HTTP/SSE, AG-UI CUSTOM, raw SSE
   └── a2ui-transport-mcp.el   stdio / Streamable HTTP, initialize, tools/call
```

Правило зависимостей: ядро не знает о транспортах. Транспорт вызывает
`a2ui--handle-message`, ядро вызывает `a2ui--send`. Связь — через структуру соединения.

### Структуры

```elisp
(cl-defstruct (a2ui--connection (:constructor a2ui--make-connection))
  name            ; строка, имя буфера без звёздочек
  kind            ; 'a2a | 'a2a-raw | 'mcp
  version         ; "v0.8" | "v0.9" | "v0.9.1" | "v1.0"
  url             ; A2A endpoint или MCP URL
  buffer          ; буфер отображения
  surfaces        ; hash surfaceId -> a2ui--surface
  surface-order   ; список surfaceId в порядке создания
  send            ; (lambda (envelope &optional meta)) для исходящих
  state           ; 'connecting | 'ready | 'busy | 'closed
  task-id         ; последний A2A taskId
  context-id      ; последний A2A contextId
  mcp             ; plist: process/server-info/tool/session-id/protocol-version
  log             ; список сырых входящих/исходящих строк
  options         ; plist настроек соединения
  last-error)

(cl-defstruct (a2ui--surface (:constructor a2ui--make-surface))
  id version catalog-id send-data-model
  components      ; hash id -> IR-узел
  root            ; id корневого компонента
  data            ; hash-таблица / alist, корень data model
  regions         ; hash ключ экземпляра (ID CONTEXT CONTAINER-KEY) -> (start . end) маркеров
  instance-parents ; hash ключ экземпляра -> ключ родительского экземпляра
  templates       ; hash ключ контейнера -> разрешённый путь массива
  rendered        ; hash (не используется)
  pending         ; поверхность создана до createSurface
  section         ; (start . end) маркеров секции поверхности
  generation)     ; номер поколения поверхности для изоляции widget-state
```

### IR-узел

```elisp
(:id "root" :type "Column" :props (("children" . <value>) ...) :raw <исходный alist>)
```

Значение (`<value>`) — одна из форм:

- `(:lit V)` — литерал (в т.ч. результат `literalString` и т.п.);
- `(:path PTR)` — привязка к data model, JSON Pointer;
- `(:call NAME ARGS)` — вызов функции (`@call` в v1.0, `call` в v0.9);
- `(:raw OBJ)` — объект/массив без привязки (children-спецификации и пр.).

## 5. Ядро (`a2ui-core.el`)

### 5.1 Определение версии и нормализация

Порядок:

1. явная версия из транспорта (`X-A2A-Extensions`, `capabilities.extensions[].uri`, MCP
   `capabilities.experimental.a2ui`) — приоритет;
2. ключ конверта: `surfaceUpdate` / `beginRendering` / `dataModelUpdate` → v0.8;
   `createSurface` / `updateComponents` / `updateDataModel` → v0.9+;
3. признаки v1.0: `@path`, `@call`, `@catalogId`, `callRendererFunction`,
   `agentFunctionResponse`, поле `version: "1.0"`;
4. поле `version` внутри конверта (`"v0.9"`, `"v1.0"`) — как в реальном потоке E2E-агента;
5. иначе — версия соединения; последний резерв — v1.0 для `createSurface` и v0.9 для остальных.

Нормализация узлов:

- v0.8: `{"id": "x", "component": {"Text": {...}}}` → `:type "Text"`, `:props {...}`;
- v0.9+: `{"id": "x", "component": "Text", "text": {...}}` → `:type "Text"`,
  `:props` = все ключи кроме `id` и `component`;
- v1.0: ключи `@catalogId`, `@accessibility`, `@metadata`, `@checks` остаются в `:props`
  как есть (рендерер смотрит `@accessibility.label`), `@path`/`@call` превращаются в
  `(:path ...)` / `(:call ...)`.

Нормализация data model:

- v0.8 `contents` → последовательность операций `set PTR VALUE` / `delete PTR`;
- v0.9+ `path`+`value` → `set` / `delete` (нет `value` — удаление);
- пустой/`/` path → замена корня.

Все операции `apply` **идемпотентны**: повтор того же сообщения не меняет состояние и не
вызывает перерисовку. Это требование протокола (сервер легально повторяет конверты в
`status.message.parts` и в финальном `artifact.parts`).

### 5.2 FSM поверхностей

| Сообщение | Поведение |
|---|---|
| `createSurface` | создаёт поверхность; существующий id без `deleteSurface` → `INTEGRITY_ERROR` через `:on-error`, состояние не меняется |
| `updateComponents` | до `createSurface` — прогрессивный рендер в автоматически созданную «pending»-поверхность, не ошибка; существующие id обновляются, новые добавляются |
| `updateDataModel` | применяет `set`/`delete`, перерисовывает только связанные узлы |
| `deleteSurface` | удаляет секцию из буфера и чистит `regions`, `components`, `data` |
| `callRendererFunction` (v1.0) | проверяет `catalogId`, регистрацию функции, `allowed-callers`, `requires-user-activation` и поверхность; исполняет функцию и отвечает `rendererFunctionResponse` |
| `agentFunctionResponse` (v1.0) | резолвит ожидающий вызов из `:pending-agent-calls`; без совпадения или без `value`/`error` пишет `INVALID_FUNCTION_RESPONSE` |
| `callAgentFunction` (v1.0, исходящий) | `a2ui-call-agent-function` и fallback-маршрутизация `@call`/`action.functionCall`; регистрирует ожидающий callback, кэширует результат на поверхности |

Функции рендерера регистрируются `a2ui-register-function` / `a2ui-unregister-function`
с `allowed-callers` (`rendererOnly`, `agentOnly`, `rendererOrAgent`) и
`requires-user-activation`. `rendererFunctionResponse` уходит через
`a2ui--connection-response-sender`: A2A отправляет его как `message/send` с DataPart,
MCP как `tools/call` `a2ui_function_response`, AG-UI как новый run в том же `threadId`
с `forwardedProps.a2uiRendererFunctionResponse` и полным конвертом в
`forwardedProps.a2ui`. Файловый транспорт канала не имеет: вызов не исполняется,
в лог пишется предупреждение `RENDERER_FUNCTION_UNAVAILABLE`. Исходящий
`callAgentFunction` реализован: `callFunction.catalogId` разрешается (явный,
поверхности, затем basic v1.0), аргументы вычисляются, ответ `agentFunctionResponse`
резолвит pending; для реактивных `@call` результат кэшируется на поверхности и
перерисовывает её. Подробности — в `docs/superpowers/specs/2026-12-16-a2ui-v10-functions-design.md`.

Неизвестный конверт: предупреждение `UNKNOWN_MESSAGE` в лог соединения, не ошибка;
`last-error` не устанавливается и обработчики ошибок не вызываются.

### 5.3 Data model (RFC 6901)

Собственная реализация, без внешних зависимостей:

```elisp
(a2ui--ptr-parse "/a/b~1c")   ; => ("a" "b/c")
(a2ui--ptr-escape "a/b~c")    ; => "a~1b~0c"
(a2ui--ptr-get DATA PTR)
(a2ui--ptr-set DATA PTR VALUE) ; автосоздание промежуточных узлов
(a2ui--ptr-delete DATA PTR)
```

Правила: числовой токен в существующем массиве — индекс; `-` — append; отсутствующий
промежуточный узел создаётся объектом, если следующий токен не числовой, иначе массивом.
Работа с `alist`-представлением JSON (`:object-type 'alist`) для сохранения порядка ключей.

`a2ui-set-data-value` создаёт обратное событие: обновляет data model и перерисовывает
привязанные узлы, но не рассылает сообщение серверу автоматически (это делает действие).

### 5.4 Разрешение значений

```elisp
(a2ui-resolve-value VAL &optional CONTEXT-PATH SURFACE)
```

- `(:lit V)` → `V`;
- `(:path PTR)` → значение по `PTR`, при `CONTEXT-PATH` — конкатенация контекста и пути;
- `(:call NAME ARGS)` → встроенные функции (`required`, `email`, `length`, `regex`,
  `and`/`or`/`not`, `@index`); неизвестная — `nil` и предупреждение;
- `(:raw OBJ)` → `OBJ` без изменений;
- для v1.0 при разрешении `DynamicBoolean` в объект с `valid` — берётся `valid`.

### 5.5 Plugin API

```elisp
(a2ui-register-component NAME RENDER-FN &key catalog override schema)
(a2ui-get-client-capabilities &optional VERSION)
(a2ui-render-child CHILD-ID &optional CONTEXT-PATH INLINE)
(a2ui-dispatch-action SOURCE-ID ACTION-NAME &optional ACTION-CONTEXT)
(a2ui-unregister-component NAME &optional CATALOG)
(a2ui-list-components &optional CATALOG)
(a2ui-call-agent-function NAME &rest OPTIONS)
```

- Реестр — хеш `(catalog . name) -> plist(:render :schema)`.
- `RENDER-FN` вызывается как `(RENDER-FN comp-def context-path surface-state)`; возвращает
  `nil` (рендер выполнен в текущий буфер через публичные хелперы) — это контракт ТЗ.
- `:catalog` по умолчанию `"standard"`; `:override` по умолчанию `t`.
- `:schema` опционален: без него inline-каталог объявляет только имена компонентов;
  со схемой — полноценный `CatalogDefinition`.
- `a2ui-get-client-capabilities` собирает `supportedCatalogIds` (стандартные v0.8, v0.9,
  v1.0 + каталог расширений пакета) и `inlineCatalogs` из зарегистрированных схем,
  в форме, ключёванной версией: `{"v0.8": {...}, "v1.0": {...}}`.

### 5.6 Действия

`a2ui-dispatch-action` строит конверт по версии поверхности:

| Версия | Конверт |
|---|---|
| v0.8 | `userAction {name, surfaceId, sourceComponentId, timestamp, context}` |
| v0.9 / v0.9.1 | `action {name, surfaceId, sourceComponentId, timestamp, context}` |
| v1.0 | `action {...}`; `action.functionCall` и неизвестный `@call` уходят как `callAgentFunction`, `rendererFunctionResponse` — отдельным ответом на `callRendererFunction` |

`context`: массив `{key, value}` из компонента разрешается в объект на отправке.
`sendDataModel` → снимок корня data model кладётся в metadata транспорта.

Встроенные имена действий (`event.context`) не отправляются на сервер, а исполняются
клиентом: `openUrl` (через `browse-url` с подтверждением), `closeSurface`, `noop`.

### 5.7 Ошибки

Одна точка: `a2ui-on-error-functions`, список функций `(CONNECTION PLIST)`; `PLIST`
содержит `:code`, `:message`, `:source`. Коды: `INTEGRITY_ERROR`, `PARSE_ERROR`,
`TRANSPORT_ERROR`, `UNKNOWN_COMPONENT`, `UNKNOWN_CATALOG`, `ACTION_ERROR`,
`VALIDATION_ERROR`.
Ошибки рендерятся в секцию `⚠` в конце буфера и всегда пишутся в лог соединения.
Предупреждения (`UNKNOWN_MESSAGE`, `RENDERER_FUNCTION_UNAVAILABLE`,
`AGENT_FUNCTION_UNAVAILABLE`, `INVALID_FUNCTION_CALL`,
`INVALID_FUNCTION_RESPONSE`, `DUPLICATE_FUNCTION_CALL`, `ACTIVITY_DELTA_UNKNOWN`,
`ACTIVITY_DELTA_INVALID`)
пишутся в лог соединения через `a2ui--report-warning` и не ставят `last-error`.

Проверка схем компонентов: `a2ui--standard-component-schemas` задаёт `required` и типы
для v0.8/v0.9/v1.0, расширения добавляют схемы через `:schema`. Отсутствующее
обязательное свойство или (в v0.9/v1.0) литерал неверного типа дают
`VALIDATION_ERROR` через `a2ui--report-error`; динамические значения не проверяются,
v0.8 проверяет только `required`. Невалидный компонент рендерится хромом
`⟪invalid: <id> (<type>): <reasons>⟫`.

## 6. Рендеринг и UX (`a2ui-widgets.el`, режим)

### 6.1 Буфер

- Одно соединение = один буфер `*a2ui:<name>*`, режим `a2ui-mode`, производный от
  `fundamental-mode` (**не** `special-mode`: он ставит `buffer-read-only t`, что ломает
  `editable-field` — проверено).
- Секция на поверхность: заголовок `── [surfaceId] ──`, затем дерево.
- «Хром» (заголовки, разделители, текст без полей ввода) получает text property
  `read-only t` + `rear-nonsticky t`. Поля ввода остаются writable.
- `a2ui--self-insert` подменяет `self-insert-command`: внутри поля — обычная вставка,
  вне поля — `user-error`, чтобы буфер нельзя было испортить руками.
- Все программные правки — внутри `atomic-change-group` с `inhibit-read-only t` и
  `inhibit-modification-hooks t`.
- `q` — `quit-window`, `g` — перерисовка всех поверхностей, `C-c C-c` — отправка
  свободного текста агенту, `C-c C-l` — лог, `C-c C-d` — data model, `C-c C-v` — JSON
  поверхности, `C-c C-k` — закрыть соединение.

### 6.2 Регионы и инкрементальные обновления

- Для каждого отрисованного узла в `regions` хранятся маркеры `(start . end)`.
  Ключ это трёхэлементный список `(component-id iterator-path container)`:
  id компонента, путь итератора (data path) или nil и ключ объемлющего узла
  или nil у корня. У корневого статического узла путь и контейнер равны nil;
  у некорневого статического узла путь равен nil, а контейнер это ключ
  объемлющего узла. Контейнер
  в ключе нужен, чтобы два разных шаблонных контейнера с одинаковыми id
  дочернего компонента и путём массива не сталкивались на одном регионе.
- `updateComponents`: грязные = изменённые узлы ∪ их предки. Перерисовывается самый
  верхний грязный узел, не вложенный в другой грязный. Остальные регионы не трогаются.
- `updateDataModel`: обратный индекс «префикс JSON Pointer → экземпляр»
  перерисовывает только зависящие экземпляры. Путь, равный пути массива шаблона
  или являющийся его предком, перерисовывает контейнер целиком; путь строго
  глубже пути массива перерисовывает один экземпляр. Записи контейнеров хранятся
  в `templates` как ключ → разрешённый путь массива; перерисовка контейнера
  забывает устаревшие записи и регионы удалённых экземпляров.
- Стриминговые сообщения копятся и сбрасываются в буфер одним `run-at-time 0`;
  для тестов — синхронный `a2ui--flush-now`.
- Новые/удалённые компоненты вне текущего грязного поддерева обрабатываются по одному.

### 6.3 Фокус

Перед перерисовкой `a2ui--save-focus` сохраняет пару `(KEY . OFFSET)` для
активного узла. KEY это трёхэлементный ключ
`(component-id iterator-path container)`, который читается из text property
`a2ui-instance` (а если его нет, из `a2ui-node`); затем выбирается самый
маленький регион, содержащий point, чтобы typed text без свойств тоже вёл к
своему экземпляру. Регион с мёртвыми маркерами игнорируется. После
перерисовки `a2ui--restore-focus` ищет сохранённый ключ прямо в таблице
`regions` и ставит point на начало региона плюс сохранённый offset, ограниченный
последней позицией региона. Поиска виджета по ключу, потом по id, и запасного
перехода к ближайшему предыдущему виджету нет. Это требование ТЗ о сохранении
фокуса при инкрементальных обновлениях.

### 6.4 Стандартный каталог

Контейнеры:

| Компонент | Реализация |
|---|---|
| `Column` | вертикально, `justify`/`align`/`distribution` |
| `Row` | горизонтально через пробелы, выравнивание по `string-width` |
| `Card` | рамка `╭─╮ │ ╰─╯`, ширина `window-body-width` минус отступ |
| `List` | `explicitList`/`array` и `template`/`object`; относительный `context-path`, `@index` |
| `Tabs` | строка `[Tab1] Tab2`, активная инвертирована; переключение `RET`/мышь |
| `Modal` | `entryPointChild`/`trigger` как кнопка, разворачивает `contentChild`/`content` с отступом |

Отображение:

| Компонент | Реализация |
|---|---|
| `Text` | `usageHint`/`variant` → лица `a2ui-h1..h5`, `a2ui-body`, `a2ui-caption`; `visual-line-mode` по настройке |
| `Divider` | `─` на ширину секции |
| `Icon`, `Image`, `AudioPlayer`, `Video` | текстовый плейсхолдер с описанием, без фейкового воспроизведения |
| `Badge`, `Progress`, `CodeBlock` | расширения каталога `a2ui-extensions`; `CodeBlock` — временный буфер, угаданный `major-mode`, `font-lock-ensure`, перенос текста с лицами |

Интерактив:

| Компонент | Реализация |
|---|---|
| `Button` | `push-button`, `RET`/мышь → `a2ui-dispatch-action` |
| `TextField` | `editable-field`, запись по привязанному пути, `:notify` для live-обновлений |
| `CheckBox` | `checkbox` |
| `MultipleChoice` / `ChoicePicker` | `menu-choice` при одиночном, список `checkbox` при `maxAllowedSelections > 1` |
| `Slider` | композит `[−] ▓▓▓░░ [＋]` + `editable-field` с валидацией диапазона |
| `DateTimeInput` | `editable-field` с проверкой формата, дата/время по `enableDate`/`enableTime` |

Неизвестный компонент → `⟪unknown: Name (id)⟫` с `help-echo` и записью `UNKNOWN_COMPONENT`
в обработчик ошибок.

### 6.5 Группы лиц

`a2ui-h1`…`a2ui-h5`, `a2ui-body`, `a2ui-caption`, `a2ui-code`, `a2ui-card-border`,
`a2ui-muted`, `a2ui-error`, `a2ui-badge`, `a2ui-progress-filled`/`-empty`.
Все наследуются от стандартных лиц, дефис `defface` с `:group 'a2ui`.

### 6.6 Механика widget.el (проверено на Emacs 30.2)

Эти детали нельзя угадать, они проверены запуском:

- **`widget-setup` обязателен.** Без него `editable-field` не работает: поле не
  «захватывает» ввод, `widget-at` возвращает nil, `widget-field-value-get` не видит
  набранное. После `widget-setup` ввод в поле работает, `widget-at` в середине поля
  возвращает `editable-field`, а вставка вне поля блокируется самим Emacs
  (`Text is read-only: "Attempt to change text outside editable field"`).
- `buffer-read-only` при этом остаётся `nil`, защита идёт через change-hooks виджетов.
  Поэтому `read-only` text properties и `[remap self-insert-command]` — подстраховка
  с более понятным сообщением, а не основной механизм.
- **Перед перерисовкой нужно сбрасывать учёт виджетов** (`widget-field-new` и
  `widget-field-list` в nil), иначе `widget-setup` сломается на маркерах удалённых полей.
- Программные правки (удаление региона, вставка) выполняются с
  `inhibit-modification-hooks t`; иначе change-hooks виджетов отвергают удаление
  региона поля.
- `:notify` вызывается на `RET` (и на `widget-value-set`), но не на каждый символ;
  сигнатура `(lambda (WIDGET &rest _))`. Запись в data model происходит по
  подтверждению ввода, а не по каждой клавише.


## 7. Транспорты

### 7.1 A2A / SSE (`a2ui-transport-a2a.el`)

- Запуск: `make-process` со списком аргументов (никогда не shell-строка), `:noquery t`,
  `:coding 'utf-8-unix`, `curl -sS -N --no-buffer -X POST`, тело — `--data-binary @<tmpfile>`.
- Заголовки: `Content-Type: application/json`, `Accept: text/event-stream`,
  **`X-A2A-Extensions: <uri выбранной версии>`** (без него сервер уходит в текстовый режим).
- Рукопожатие: GET `<url>/.well-known/agent-card.json`, фолбэк `agent.json`; версия
  выбирается из `capabilities.extensions[]` по префиксу `https://a2ui.org/a2a-extension/a2ui/v`,
  при нескольких — приоритет v1.0 > v0.9.1 > v0.9 > v0.8 (настраивается).
- Метод по умолчанию `message/stream`; `message/send` для не-стримингового режима.
  `params.message` = `{role, messageId, parts, contextId?}` (без `taskId`):
  терминальный статус задачи (`completed`, `failed`, `canceled`, `rejected`)
  очищает `taskId`, и продолжение несёт только `contextId` (сервер отвергает новое
  сообщение со ссылкой на завершённую задачу). `metadata.a2uiClientCapabilities`
  версионно-ключеваный.
- Разбор ответа: поддерживаются обе формы A2A — `result.{task,message,statusUpdate,artifactUpdate}`
  и `kind: "task"|"message"|"status-update"|"artifact-update"` (проверено: v0.9.1-сервер
  отдаёт kebab-case `kind`, конверты в `result.status.message.parts` и `result.artifact.parts`).
- Извлечение A2UI из парта: `metadata.mimeType` ∈ {`application/a2ui+json`,
  `application/json+a2ui`} **или** MIME на уровне парта; объект `data` считается конвертом,
  если содержит один из ключей конвертов; массив/wrapper разворачивается. Версия берётся
  из поля `version` внутри конверта, если она есть.
- Дедупликация: хеш `(surfaceId . serialized)` в пределах хода; повтор не применяется.
- Raw / AG-UI: `data:` это либо голый конверт, либо AG-UI-событие. Из AG-UI берутся
  `CUSTOM` с `name` ∈ {`a2ui`, `a2ui.message`, `a2ui.surface`} (legacy),
  `ACTIVITY_SNAPSHOT` и `ACTIVITY_DELTA` с `activityType` `a2ui-surface` (конверты в
  `content.a2ui_operations`), а также текст и жизненный цикл запуска; прочие типы
  игнорируются.
- Активности AG-UI: `ACTIVITY_SNAPSHOT` сохраняет `content` по `messageId` в options
  соединения `:activities`; повтор с `replace: false` и тем же `messageId` игнорируется.
  `ACTIVITY_DELTA` применяет RFC 6902 JSON Patch к сохранённому содержимому
  (`a2ui--json-patch-apply`, семантическое равенство в `test`, корректный префикс для
  `move`); неизвестный `messageId` даёт `ACTIVITY_DELTA_UNKNOWN`, отсутствующий или
  некорректный `patch` даёт `ACTIVITY_DELTA_INVALID`.
- Жизненный цикл AG-UI: `RUN_STARTED` запоминает `threadId` в `contextId`,
  `RUN_FINISHED` явно завершает ход без дополнительных действий, `RUN_ERROR` сообщает
  ошибку.
- Логирование кадров: `a2ui--log-frame` пишет `(TIME 'received|'sent TEXT)` в лог
  соединения на A2A/AG-UI и MCP; заголовки запросов в лог не попадают.
- Действия: POST `message/send` с `DataPart` (`application/a2ui+json`) и `contextId`
  последней задачи (без `taskId`); при `sendDataModel` снимок data model кладётся в
  metadata.
- Завершение: `SIGTERM` процессу при закрытии соединения; stderr — в лог.

### 7.2 SSE-парсер (чистая функция, общая для A2A и MCP HTTP)

```elisp
(a2ui-sse-feed STATE CHUNK)   ; STATE — хеш/plist, возвращает список событий
```

- Накапливает `event:`, `data:`, `id:`, `retry:`; multi-line `data` склеивается через `\n`.
- Диспатч по пустой строке. Строки, начинающиеся с `:` (пинги вида `: ping - ...`),
  игнорируются — без этого реальный поток ломается на первом пинге (проверено).
- Устойчив к разбиению входа в любом месте, включая разрыв внутри `\r\n`, внутри имени
  поля и внутри многобайтового символа (буферизация по байтам, декодирование — после
  сборки полной линии).

### 7.3 MCP (`a2ui-transport-mcp.el`)

- stdio: `make-process :command (list BIN ...ARGS) :connection-type 'pipe :coding 'utf-8-unix`,
  newline-delimited JSON-RPC; неполные строки буферизуются; stderr — в лог.
- HTTP (Streamable): POST JSON-RPC с `Accept: application/json, text/event-stream`;
  ответ — JSON или SSE (тот же парсер); `Mcp-Session-Id` из ответа повторяется в запросах.
- Handshake: `initialize` с `protocolVersion`, `capabilities.experimental.a2ui`,
  `clientInfo`; затем `notifications/initialized`. Версия протокола берётся из ответа.
- Рендер: `tools/call`; A2UI извлекается из `_meta["org.a2ui/ui"]` (и legacy `_meta.ui`)
  с дочитыванием `a2ui://`-ресурса через `resources/read`, либо из `content[]` типа
  `resource` с A2UI MIME, либо из `structuredContent`.
- Действия: `tools/call` привязанного инструмента; без привязки — уведомление
  `notifications/a2ui/action`; поведение настраивается.
- Закрытие: `delete-process` дочернего процесса, лог сохраняется.

### 7.4 Файловый транспорт

`a2ui-render-file` принимает JSON-массив, JSONL и YAML-преобразованные сценарии
(конвертация — внешняя, пакет YAML не парсит). Режим симуляции стриминга гонит вход
через тот же парсер разбиением на N частей — так проверяется устойчивость, а не рендер.

## 8. Тесты

### 8.1 Unit (ERT, `test/a2ui-test.el`, без сети)

- JSON Pointer: escape/unescape, массивы, `-`, автосоздание узлов, удаление, корень.
- Нормализация: v0.8 nested и `contents`; v0.9 плоский и `path`+`value`; v1.0 `@path`/`@call`;
  определение версии по каждому признаку; `version` внутри конверта.
- FSM: `INTEGRITY_ERROR`, прогрессивный рендер, `deleteSurface`, повторное применение
  (идемпотентность), неизвестный конверт.
- `a2ui-resolve-value`: литералы, пути, контекст итератора, `@index`, функции, `valid`-коэрция.
- Реестр: регистрация, `:override nil`, `:catalog`, capabilities для трёх версий.
- Действия: конверты v0.8/v0.9/v1.0, разворачивание `context` из массива в объект,
  `sendDataModel`.
- Функции рендерера: регистрация, `allowed-callers`, `catalogId`, ответ через A2A/MCP
  и AG-UI (`forwardedProps`), fail-closed только на файловом транспорте,
  `agentFunctionResponse`, исходящий `callAgentFunction`, fallback `@call` с кэшем.
- Валидация схем (`VALIDATION_ERROR`, `⟪invalid: ...⟫`), RFC 6902 JSON Patch,
  хранилище активностей `ACTIVITY_SNAPSHOT`/`ACTIVITY_DELTA`, логирование кадров.
- Дифф: выбор узла для перерисовки, обратный индекс путей, сохранение фокуса.

### 8.2 Парсеры как чистые функции

SSE- и JSONL-парсеры гоняются по **каждому** смещению разбиения входа (посимвольно и
блоками 1/2/3/7 байт). Для SSE дополнительно: пинги `:`, multi-line `data`, `\r\n`,
обрезанный хвост. Это прямое требование ТЗ о посимвольном стриминге.

### 8.3 Widget-тесты (batch)

Рендер каждой поверхности в temp-буфер: наличие ожидаемого текста, значения виджетов,
text properties узлов, `read-only` на хроме и его отсутствие на полях, отсутствие ошибок.

### 8.4 Транспортные тесты без сети

Подставной процесс вместо `curl` (pipe + заранее заготовленный SSE): сборка JSON-RPC,
заголовок `X-A2A-Extensions`, `a2uiClientCapabilities`, извлечение из `status.message.parts`
и `artifact.parts`, дедупликация повторов.

### 8.5 E2E (`test/e2e/`)

| Стенд | Источник | Что проверяет |
|---|---|---|
| 1. JSONL/SSE-сценарии | `specification/{v0_8,v0_9,v1_0}/json/sample.json`, `conformance/e2e/*.yaml` | рендер и устойчивость парсера при симуляции стриминга |
| 2. `restaurant_finder` | `samples/agent/adk/restaurant_finder` на :10002 с `GEMINI_API_KEY`, `GOOGLE_GEMINI_BASE_URL=http://localhost:4000`, `GOOGLE_GENAI_API_VERSION=v1beta`, `MODEL_NAME` | agent card, расширения v0.8/v0.9, создание задачи, список карточек, действие (LLM-часть — при доступном бэкенде) |
| 3. MCP | `samples/community/mcp/*` как дочерний процесс | `initialize` с capabilities, `tools/call`, рендер |
| 4. Scripted E2E-агент | `e2e/agents/python` на :10010, `--format direct_json` | v0.9.1 и v1.0, детерминированные сценарии (login-форма проверена: 6 SSE-блоков, 6 конвертов) |

Результаты — в `test/e2e/REPORT.md`, с явной пометкой, что стенд 2 зависит от доступности
LLM-бэкенда.

### 8.6 Приёмка

- `emacs --batch -f batch-byte-compile *.el` — 0 ошибок; отдельный прогон с
  `byte-compile-error-on-warn t` — 0 предупреждений.
- `emacs --batch -l ert -l test/a2ui-test.el -f ert-run-tests-batch-and-exit` — 100%.
- Отчёт E2E по четырём стендам.
- `README.md`: подключение к A2A и MCP, горячие клавиши, руководство по сторонним виджетам.

## 9. Публичный API

```elisp
;; команды
a2ui-connect-a2a URL &optional VERSION
a2ui-connect-mcp COMMAND-OR-URL
a2ui-render-file FILE &optional STREAM
a2ui-disconnect
a2ui-send-message TEXT

;; ядро
a2ui-register-component NAME RENDER-FN &key catalog override schema
a2ui-unregister-component NAME &optional CATALOG
a2ui-list-components &optional CATALOG
a2ui-get-client-capabilities &optional VERSION
a2ui-resolve-value VAL &optional CONTEXT-PATH SURFACE
a2ui-set-data-value PATH VALUE &optional SURFACE
a2ui-render-child CHILD-ID &optional CONTEXT-PATH INLINE
a2ui-dispatch-action SOURCE-ID ACTION-NAME &optional ACTION-CONTEXT

;; настройка
a2ui-default-version          ; "auto" | "v0.8" | "v0.9.1" | "v1.0"
a2ui-write-deprecated-mime    ; nil — писать application/a2ui+json
a2ui-send-data-model-default  ; подставлять ли sendDataModel при создании поверхности
a2ui-stream-flush-delay       ; 0 = через run-at-time 0
a2ui-catalog-extensions       ; имя каталога расширений, по умолчанию "a2ui-extensions"
```

## 10. Открытые вопросы

1. Нужен ли отдельный буфер на поверхность как опция (сейчас — секции в одном буфере).
2. Отправлять ли `sendDataModel` всегда, даже если сервер не просил.
3. Нужна ли поддержка `Vec`-представления JSON в data model (сейчас — только alist,
   порядок ключей сохраняется).

Решения по этим пунктам не блокируют реализацию: выбраны значения по умолчанию,
описанные выше.
