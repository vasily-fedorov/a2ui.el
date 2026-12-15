# Дизайн перевода рендерера `a2ui.el` на `vui.el`

Дата: 2026-12-15. Область: `a2ui-render.el` и `a2ui-widgets.el`, плюс
минимальные правки `a2ui-core.el` (ревизия поверхности) и
`a2ui-transport-a2a.el` (стриминговый текст агента). Ядро протокола,
валидация, JSON Pointer, реестр функций, транспорты A2A/MCP и `curl`
не переписываются.

## 1. Цель

Заменить самодельный слой `widget.el`-рендеринга на декларативный
`vui.el`:

- убрать ручную машинерию регионов, dirty-roots, обратного индекса
  путей, починки концов регионов, сброса `widget-field-list` и вызовов
  `widget-setup`;
- получить готовое сохранение point/полей, layout-примитивы и
  keyed-reconciliation;
- сделать контракт сторонних компонентов декларативным: renderer
  возвращает vnode.

Не цель: убирать `curl` и писать нативный HTTP/1.1 + TLS-клиент. Это
отдельная транспортная задача; здесь HTTP-пути транспортов остаются как
есть.

## 2. Принятые решения

1. `vui.el` — внешняя зависимость в `Package-Requires`:
   `((emacs "30.1") (vui "1.4.0"))`. Не вендорится.
   `vui.el` распространяется под GPL-3.0-or-later отдельным пакетом;
   код `a2ui.el` остаётся Apache-2.0, код `vui.el` в репозиторий не
   копируется.
2. Один `vui-mount` на буфер соединения. Поверхности — keyed-компоненты,
   транскрипт агента — `vui-stream` под ними.
3. `a2ui-register-component` сохраняет имя и аргументы; `RENDER-FN`
   вызывается как `(RENDER-FN COMP-DEF CONTEXT-PATH SURFACE)` и
   возвращает vnode (или список vnode / nil), ничего не вставляя в буфер.
4. Поля контролируются моделью данных (controlled-from-model):
   значение читается из data model, ввод пишет в модель через
   `a2ui-write-value`.
5. Публичный API плагинов — список из раздела 6. Императивные
   `a2ui--insert-chrome` / `a2ui--newline-indent` и `inline`-аргумент
   `a2ui-render-child` удаляются.
6. Тест
   `a2ui-widget-text-field-keeps-typed-text-when-sibling-writes`
   осознанно меняет ожидание: после записи в тот же путь другим
   виджетом поле показывает значение модели.

## 3. Архитектура рендеринга

### 3.1 Буфер и режим

- `a2ui-mode` производится от `vui-mode` (`define-derived-mode`).
  `vui-mode` уже даёт `TAB`/`S-TAB`, `RET` по элементу, protects
  не-полевой текст через свои change-hooks, и обрабатывает `q`/`g`
  внутри поля как self-insert.
- В `a2ui-mode-map` остаются только специфичные для A2UI клавиши:
  `q`/`g` (с self-insert внутри поля), `C-c C-c` (отправить текст),
  `C-c C-l`, `C-c C-d`, `C-c C-v`, `C-c C-k`. Навигация и активация
  элементов — из `vui-mode`.
- Удаляются `a2ui--inside-field-p`, `a2ui--no-edit`, `a2ui--activate`,
  `remap self-insert-command`, ручное управление `buffer-read-only`.
- `a2ui-refresh` (`g`) запрашивает полную перерисовку корня: все
  поверхности читаются заново из core.
- В `a2ui--buffer-create`: включить `a2ui-mode`, создать
  `vui-make-stream "\n\n"` и сохранить handle в buffer-local
  `a2ui--stream`, затем смонтировать корневой компонент:
  `(vui-mount (vui-component 'a2ui-root :connection connection :stream stream) buffer)`.
- `truncate-lines nil`, `line-spacing 0`, `visual-line-mode 1`
  сохраняются.

### 3.2 Корневой компонент и поверхности

Корневой компонент `a2ui-root` (`vui-defcomponent`):

- пропы: `:connection`, `:stream`;
- состояние: `tick` (счётчик запросов перерисовки);
- `:render`:
  1. ошибки соединения (до 5 последних, как сейчас) — заголовок
     `⚠ errors` и строки `  CODE: message` с лицом `a2ui-error`;
  2. поверхности в `a2ui--connection-surface-order`, каждая —
     keyed-компонент `a2ui-surface` с ключом
     `(a2ui surface-id generation)` и пропами `:surface`, `:revision`;
  3. `(vui-stream stream)` — транскрипт агента.

Компонент `a2ui-surface`:

- `:should-update` сравнивает `:revision` из `props` и `prev-props`;
  (проп `:surface` — мутируемый объект, поэтому сравнение идёт только
  по ревизии);
- `:render` рисует заголовок `── [surfaceId] ──` лицом `a2ui-h3`,
  затем корень поверхности (или заглушки `(waiting for beginRendering)`
  / `(empty surface)`) через общий обход узлов.

Узлы рендерятся компонентом `a2ui-node` (или функцией, возвращающей
`vui-component`):

- ключ инстанса — полный A2UI-ключ с префиксом поверхности:
  `(a2ui surface-id generation instance-key)`, где `instance-key` —
  старый трёхэлементный `(component-id iterator-path container-key)`.
  `generation` в ключе сбрасывает локальное состояние при
  `deleteSurface` и пересоздании поверхности;
- при построении vnode инстанс записывается в `a2ui--surface-rendered`,
  а контейнер шаблона — в `a2ui--surface-templates`;
- отсутствующий/невалидный/неизвестный/упавший узел возвращает
  vnode-заглушку (`⟪missing: …⟫`, `⟪invalid: … (Type): …⟫`,
  `⟪unknown: … (id)⟫`, `⟪error: Type⟫`) с `:help-echo`, как раньше,
  и репортит ошибку через `a2ui--report-error`;
- при вызове renderer'а динамически связываются
  `a2ui--current-surface`, `a2ui--current-connection`,
  `a2ui--render-node-key` (ключ текущего узла) и
  `a2ui--render-context` (iterator path), чтобы публичные
  `a2ui-render-child`/`a2ui-render-children` работали с той же
  сигнатурой, что и раньше.

### 3.3 Ревизии и запрос перерисовки

- В `a2ui--surface` добавляется слот `revision` (number, старт 0).
  `a2ui--surface-touch` увеличивает его; вызывается при изменении
  компонентов, данных, создании поверхности, а также из
  `a2ui-write-value`.
- `a2ui--apply-result-now` больше не патчит регионы: он только
  применяет изменения к core (и при необходимости трогает ревизии).
- `a2ui--flush` после применения всей очереди один раз запрашивает
  перерисовку корня: `(vui-set-state :tick #'1+ (vui-get-instance buffer))`.
  Отложенный рендер vui (`vui-render-delay`, по умолчанию 0.01 с)
  батчит частые обновления. Если связан `a2ui--render-synchronously`,
  после запроса вызывается `vui-flush-sync`.
- `a2ui--redraw-surface` сводится к `a2ui--surface-touch` +
  запросу перерисовки. `a2ui-render-connection` остаётся публичной
  точкой полной перерисовки (трогает ревизии и запрашивает рендер).
- Перед сборкой vnode поверхности реестры `rendered` и `templates`
  очищаются (как раньше очищались регионы), чтобы удалённые инстансы
  не оставались в `a2ui--referencing-instances`.
- Из `a2ui-widgets.el` удаляется `a2ui--widget-state` и вся связка
  `a2ui--state*`; локальное UI-состояние (активная вкладка, открытый
  Modal, черновик `DateTimeInput`) живёт в `:state` vui-компонентов и
  сбрасывается сменой ключа с generation.

### 3.4 Транскрипт агента и `vui-stream`

- Стрим создаётся один раз на буфер: `(vui-make-stream "\n\n")`,
  хранится в buffer-local `a2ui--stream` и передаётся в `a2ui-root`.
- `a2ui--insert-agent-text` больше не вставляет текст в буфер:
  - ничьи/пустые строки игнорируются как раньше;
  - непустой текст добавляется в стрим как `(vui-text trimmed :face 'a2ui-body)`:
    `(vui-stream-append a2ui--stream vnode)`.
- `a2ui--agent-texts` удаляется; источник истины для транскрипта —
  список элементов `vui-stream`, который vui переигрывает при
  ререндере корня.
- Стриминговые чанки AG-UI (`TEXT_MESSAGE_CHUNK` и рост того же
  `messageId`):
  - первый чанк — `vui-stream-append`;
  - продолжение того же `messageId` — `vui-stream-update-last` с
    накопленным текстом.
  Поэтому поля `:chunk-marker` больше не нужны; `:chunk-message`
  остаётся для определения продолжения. `TEXT_MESSAGE_START/CONTENT/END`
  по-прежнему копят текст в `:text-buffer` и на END добавляют абзац.
- Стрим стоит последним элементом корневого `vui-vstack`, вне
  измеряющих layout-контейнеров (`box`/`table`/`flex`/`grid`), поэтому
  `vui-stream-append` и `vui-stream-update-last` пишут in-place O(1) без
  ререндера корня.

## 4. Поля и запись в data model

### 4.1 Общее правило

- Все поля берут значение из data model и пишут в неё через публичный
  `a2ui-write-value PATH VALUE &optional SURFACE`:
  - `(a2ui-set-data-value path value surface)` — чистое изменение
    модели; если вернуло non-nil, трогает ревизию поверхности и
    запрашивает перерисовку.
- `a2ui-set-data-value` остаётся чистым API ядра (без побочного рендера).
- Скипа «инстанс под point не перерисовывается» и
  `a2ui--node-containing-point` больше нет: vui сохраняет point/поле
  по дереву и `:key`.
- Интерактивные элементы получают `:key` на основе полного ключа узла
  (плюс имя свойства/слот для нескольких полей в одном узле). Это
  сохраняет фокус и поле при наличии/исчезновении соседей.
- `vui-flush-sync` из `:on-change` не вызывается; синхронность нужна
  только тестам и задаётся `a2ui--render-synchronously`.

### 4.2 Виджеты

- `TextField`: `vui-field` с `:value` из модели, `:size (max 20 (1+ length))`,
  `:placeholder` из hint/label, `:on-change` → `a2ui-write-value`.
  Для obscured/password — `vui-field :secret t` (ввод inline вместо
  кнопки+`read-passwd`).
- `CheckBox`: `vui-checkbox` с `:checked (eq value t)`, `:label`,
  `:on-change` пишет `t` или `a2ui--false`. Только JSON `true` —
  checked, как и раньше.
- `ChoicePicker`/`MultipleChoice`:
  - одиночный выбор — `vui-select` с опциями `(value . label)`;
    значение вне списка/`null` падает на первый пункт, как сейчас;
  - множественный — список `vui-checkbox`; при превышении
    `maxAllowedSelections` значение не пишется и чекбокс остаётся
    выключенным (контролируемое состояние).
- `Slider`: композит `vui-hstack` из `vui-button "−"`, `vui-text`
  readout, `vui-button "+"`. Обработчик читает текущее значение из
  модели (`a2ui-resolve-value`) в момент клика, а не из замыкания,
  зажимает в диапазон и пишет `a2ui-write-value`.
- `DateTimeInput`: отдельный `vui-defcomponent` с `:state ((draft value)
  (written value))`. Правки обновляют `draft`; в модель пишется только
  значение, прошедшее regexp, с запоминанием `written`; в `:on-update`
  изменившийся проп, не равный `written`, подменяет `draft` (внешнее
  обновление).
- `Tabs`: `vui-defcomponent` с `:state ((active 0))`; активная вкладка
  хранится в компоненте, а не в `a2ui--widget-state`.
- `Modal`: `vui-defcomponent` с `:state ((open nil))`.

## 5. Стандартный и расширенный каталоги

- `Column` → `vui-vstack`; `Row` → `vui-hstack :spacing 2`;
  `List` → `vui-vstack`/`vui-hstack` (шаблонные массивы — через
  `a2ui-render-children`/`vui-list` с ключом по iterator path);
  `Card` → `vui-vstack` с рамкой `╭─╮ │ ╰─╯` и лицами
  `a2ui-card-border`; `Divider` → `vui-text` из `─` лицом `a2ui-muted`.
- `Text` → `vui-text` с лицами `a2ui-h1…h5`/`a2ui-body`/`a2ui-caption`
  и прежним правилом Markdown-заголовков.
- `Icon`/`Image`/`AudioPlayer`/`Video` → `vui-text`-плейсхолдеры, как
  сейчас (с `:help-echo` где он был).
- `Badge`/`Progress` (каталог `a2ui-extensions`) → `vui-text` с
  соответствующими лицами; `Progress` считает полосу так же.
- `CodeBlock`: подсветка через временный буфер и font-lock
  сохраняется; строки передаются в `vui-text` уже propertized-строками
  без `:face` (чтобы лица токенов не перетирались), с отступом.
- `Button` → `vui-button` с `:on-click`, который в замыкании
  перевязывает `a2ui--current-surface` (и буферный
  `a2ui--current-connection`) и вызывает `a2ui-dispatch-action` с сырым
  context-объектом.

## 6. Публичный API плагинов

Регистрация:

```elisp
(a2ui-register-component NAME RENDER-FN &key catalog override schema)
```

`RENDER-FN` вызывается как `(RENDER-FN COMP-DEF CONTEXT-PATH SURFACE)`
и возвращает vnode, список vnode или nil. `override`, `catalog`,
`schema` и inline-каталоги не меняются.

Публичные помощники:

| Функция | Поведение |
|---|---|
| `a2ui-node-prop NODE PROP` | сырое свойство IR-узла |
| `a2ui-node-value NODE PROP &optional CONTEXT-PATH SURFACE` | разрешает биндинг (`@path`/`@call`) |
| `a2ui-node-string NODE PROP &optional CONTEXT-PATH SURFACE` | значение как строка или nil, если свойства нет |
| `a2ui-render-child CHILD-ID &optional CONTEXT-PATH` | vnode дочернего компонента; заглушки и репорт ошибок как у встроенного каталога |
| `a2ui-render-children NODE PROP &optional CONTEXT-PATH` | список vnode для `children`/шаблона; понимает `explicitList`, `componentId`/`path`, пустой шаблон |
| `a2ui-write-value PATH VALUE &optional SURFACE` | запись в data model + запрос перерисовки |
| `a2ui-dispatch-action SOURCE-ID ACTION-NAME &optional ACTION-CONTEXT` | без изменений |
| `a2ui-resolve-value VAL &optional CONTEXT-PATH SURFACE` | без изменений |

Контейнеры пишутся декларативно:

```elisp
(a2ui-register-component "Column"
  (lambda (node context surface)
    (apply #'vui-vstack
           (a2ui-render-children node "children" context surface))))

(a2ui-register-component "Row"
  (lambda (node context surface)
    (apply #'vui-hstack :spacing 2
           (a2ui-render-children node "children" context surface))))
```

Удаляется из публичного контракта и рендерера:

- `a2ui--insert-chrome`, `a2ui--insert-value`, `a2ui--newline-indent`,
  `a2ui--current-indent`, `inline`-аргумент `a2ui-render-child`;
- `a2ui--widget-state*`, `a2ui--state*`, `a2ui--write-path`;
- регионы-маркеры, `a2ui--surface-instance-parents`,
  `a2ui--surface-section`, `a2ui--save-focus`/`a2ui--restore-focus`,
  `a2ui--patch-node`, dirty-roots и `a2ui--write-path`;
- `a2ui--surface-regions`, `a2ui--node-region` и связанные с ними поля
  и функции структуры поверхности.

В `a2ui--surface` остаются два лёгких реестра, заполняемых при сборке
vnode (без маркеров и оверлеев):

- `rendered` — множество ключей инстансов, отрисованных в поверхности;
- `templates` — отображение «ключ контейнера → разрешённый путь
  массива».

Они нужны `a2ui--referencing-instances` и `a2ui-bindings-referencing`
(относительные биндинги в шаблонах, тесты `a2ui-template-*`), но теперь
не участвуют в патчинге. Сами `a2ui--referencing-instances`,
`a2ui-bindings-referencing`, `a2ui--collect-bindings` и
`a2ui--binding-matches-p` в `a2ui-core.el` сохраняются. Лица
(`a2ui-h1…`, `a2ui-body`, `a2ui-card-border`, …) остаются публичными.

## 7. Тесты и проверка

- Все 261 существующий ERT-тест должны проходить; тесты, завязанные на
  реализацию рендерера, переписываются, а не удаляются:
  - `a2ui-test--find-widget` и обращения к `widget-at`,
    `widget-apply-action`, `widget-value`, `widget-field-*` заменяются
    на `vui-element-at`, `vui-element-by-key`, `vui-field-at`,
    `vui-field-value`, `vui-activate`, `vui-key-at`;
  - тесты, проверяющие `a2ui-node`/`a2ui-instance` text properties,
    `a2ui--surface-regions`, `a2ui--patch-node`, `a2ui--save-focus`,
    `a2ui--widget-reset`, `widget-field-list`, переписываются на
    проверку результата в буфере, key-идентичности (`vui-key-at`),
    сохранения point и инкрементального поведения vui;
  - `a2ui-widget-text-field-keeps-typed-text-when-sibling-writes`
    меняет ожидание на controlled-from-model: поле после записи в тот
    же путь показывает значение модели;
  - тесты шаблонов через `a2ui-test--key-for` переводятся на проверку
    отрисованных строк/ключей `vui-key-at` и/или на чистые функции
    построения ключей инстансов.
- Новые тесты:
  - плагинный контракт: `RENDER-FN`, возвращающий vnode, в том числе
    с `vui-defcomponent` и локальным состоянием;
  - controlled-поля и `DateTimeInput`-черновик;
  - `Tabs`/`Modal` состояние и сброс через generation;
  - транскрипт на `vui-stream` (обычный абзац, чанки, ререндер
    поверхности не теряет текст);
  - `a2ui-write-value` и синхронный/отложенный рендер.
- `a2ui-pkg.el`: `Package-Requires` с `(emacs "30.1")` и
  `(vui "1.4.0")`.
- `test/run-tests.sh` и команда компиляции должны находить `vui.el`
  (например, через `VUI_DIR` или `package-user-dir`); при отсутствии
  `vui` тест-раннер и компиляция завершаются понятной ошибкой.
- Компиляционный гейт остаётся нулевым по предупреждениям
  (`byte-compile-error-on-warn t`), с `vui` в load-path; `.elc`
  удаляются после прогона.
- Проверка на живых стендах (`docs/testing.md`, `docs/e2e-report.md`)
  повторяется после миграции; старые результаты считаются
  историческими.

## 8. Документация и границы

- `README.org`: убрать «no external Emacs packages», добавить установку
  зависимости `vui`; переписать раздел «Writing a widget package» на
  возврат vnode и новый API; клавиши и команды остаются прежними.
- `AGENTS.md`: обновить окружение (нужен `vui.el`), убрать тезис о
  built-ins-only, описать загрузку `vui` для тестов/компиляции.
- `docs/testing.md`: отметить использование vui, способ запуска тестов
  и e2e.
- `docs/templates.md`: ключи регионов заменяются на ключи vnode;
  объяснение, почему шаблонный инстанс различается iterator path,
  остаётся в силе.
- Комментарии `R<n>` в `a2ui-core.el`/транспортах не трогаются, кроме
  тех, что прямо относятся к удалённой модулем рендеринга машинерии;
  их перенос формулируется в плане реализации до правок.

## 9. Риски и открытые вопросы

- Стоимость полного ререндера поверхности: перестраивается всё vtree
  поверхности при любом её изменении. Для типичных A2UI-поверхностей
  ожидаемо приемлемо; если измерение покажет проблему, следующий шаг —
  мемоизация `a2ui-node` по ревизии его поддерева/`should-update`.
- Длинный транскрипт при обновлениях поверхностей: ререндер корня
  переигрывает `vui-stream` из модели (O(длина)); on-line стриминг
  остаётся O(1), потому что пишет в стрим напрямую. Если станет
  горячо, оптимизировать отдельно.
- `vui-render-delay` по умолчанию 0.01 с: тесты и синхронные сценарии
  обязаны вызывать `vui-flush-sync` через `a2ui--render-synchronously`;
  при пользовательском `vui-render-delay nil` набор/удаление в полях
  может вести себя как описано в известном ограничении vui.
- Ширина `Card`/`Divider` в batch-тестах: `window-body-width` может
  быть мала/не определена; проверять отрисовку с явной шириной или
  допусками, как в текущих тестах.
- Проверка сохранения font-lock-лиц `CodeBlock` в `vui-text` без
  `:face` — обязательный пункт spike/тестов.
