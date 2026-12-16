# Дизайн: read-only Org-виджет (`OrgView`) на базе `vui-modes.el`

Дата: 2026-12-16 (пересмотр предыдущей редакции). Область: `a2ui.el`,
`a2ui-pkg.el`, заголовки `Package-Requires` всех модулей, `a2ui-widgets.el`,
`test/run-tests.sh`, `test/a2ui-test.el`, `README.org`, `AGENTS.md`,
`docs/testing.md`. Предварительная правка в соседнем пакете
`../vui-modes.el` (`vui-modes.el` и его тесты). Ядро протокола
(`a2ui-core.el`), рендерер (`a2ui-render.el`) и транспорты не меняются.

## 1. Цель и границы

Дать A2UI-поверхности read-only виджет `OrgView`, который рендерит
Org-разметку из dataModel с родной подсветкой `org-mode`, опциональным
`org-modern` и сворачиванием заголовков по `TAB`. Вся работа с режимами
(скрытые буферы, font-lock, кэш, свойства, фолдинг, навигация) уже
реализована отдельным пакетом `vui-modes.el`; `a2ui.el` предоставляет
только адаптер: разрешает свойство `text` из dataModel и регистрирует
компонент в каталоге расширений со схемой.

Входит:

- зависимость от `vui-modes.el` 0.1.0 в `Package-Requires` и её загрузка в
  тестовом раннере и compile gate (`VUI_MODES_DIR`, по умолчанию
  `../vui-modes.el`);
- компонент `OrgView` в `a2ui-catalog-extensions` со схемой для
  `inlineCatalogs`;
- интеграционные ERT-тесты: подсветка, binding, валидация, свойства,
  фолдинг, навигация, keymap, пустой текст, работа без `org-modern`,
  каталог и capabilities;
- предварительная правка `vui-modes--goto-property` и
  `vui-modes--property-at-point` в `../vui-modes.el`, чтобы навигация и
  фолдинг работали внутри отступов (см. раздел 2.6).

Не входит:

- собственный движок подсветки, кэш, пул буферов, defcustom и keymap в
  `a2ui.el`: всё это живёт в `vui-modes.el` и не дублируется;
- запись в dataModel из виджета (`a2ui-write-value`), редактирование
  текста, отправка `userAction`/`action`/`functionCall`;
- файлы и пути: виджет получает только текст из dataModel;
- публичный `a2ui-register-mode-widget` и API для сторонних виджетов;
- escape hatch «открыть в отдельном буфере с живым режимом»;
- другие режимы (diff, vtable, compilation) и интеграция `CodeBlock` с
  `vui-modes` (отдельная задача);
- разбор Org через `org-element` и полноценная интерактивность Org.

## 2. Принятые решения

1. **`vui-modes.el` — внешняя зависимость, как `vui.el`.** Версия
   `0.1.0` добавляется в `Package-Requires` в `a2ui.el`, `a2ui-pkg.el` и
   заголовки всех шести модулей; `a2ui-widgets.el` делает
   `(require 'vui-modes)`. Исходники `vui-modes.el` в репозиторий не
   копируются. Для разработки и тестов используется соседний checkout:
   `VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"`.
2. **Тонкий адаптер.** Регистрация `OrgView`:

   ```elisp
   (a2ui-register-component
    "OrgView"
    (lambda (node context surface)
      (vui-modes-org-view (a2ui-node-string node "text" context surface)
                          :key (a2ui--widget-key 'org-view)))
    :catalog a2ui-catalog-extensions
    :schema (a2ui-json-parse
             "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":[\"string\",\"object\"]}},\"required\":[\"text\"]}"))
   ```

   `:key` обязателен: команды `vui-modes` находят инстанс по `:key`
   через `vui-key-at`/`vui-get-instance-by-key`. `:keymap` не
   передаётся: используется встроенный `vui-modes-org-view-map`
   (`TAB`/`<tab>` — фолдинг, `n`/`p` — заголовки).
3. **Свойство `text`.** Строка-литерал или binding-объект
   (`{"path": "/..."}`) в dataModel; разрешается существующим
   `a2ui-node-string`. `null`/пустая строка/пробелы → `vui-modes-org-view`
   возвращает `nil`, виджет ничего не рисует. Других свойств (файлов,
   путей) нет.
4. **Поведение и свойства — из `vui-modes`.** Разметка и текст приходят с
   текстовыми свойствами `vui-modes-org-path` и `vui-modes-org-heading`;
   локальное состояние `:collapsed` живёт в компоненте
   `vui-modes--org-view` и переживает перерисовки поверхности; фолдинг не
   меняет dataModel и не отправляет действий; клавиши, не определённые в
   keymap виджета (`q`, `g`, стрелки, `RET`, `C-c ...`), продолжают
   работать из `a2ui-mode`/`vui-mode`. Настройка `org-modern` —
   `vui-modes-org-modern`, отдельного `a2ui`-defcustom нет.
5. **Каталог расширений становится inline-каталогом.** У `OrgView` есть
   `:schema`, поэтому `a2ui-catalog-extensions` попадает в
   `supportedCatalogIds` и `inlineCatalogs`; в его определении только
   `OrgView` (у `Badge`, `Progress`, `CodeBlock` схем нет). Существующий
   тест изоляции каталога и тест inline-каталога обновляются.
6. **Правка в `vui-modes.el` (предусловие).** В `a2ui.el` дочерние
   компоненты `Column` рендерятся с отступом (`vui-vstack :indent 2`), а
   `vui-modes--goto-property` и `vui-modes--property-at-point` читают
   свойство и ключ с `line-beginning-position`, то есть с пробелов
   отступа, где нет `vui-modes-org-heading` (и ключ может относиться к
   другому уровню). Из-за этого `n`/`p` внутри `Column` не двигают point,
   а `TAB` на отступе не сворачивает заголовок. В `../vui-modes.el`
   добавляется `vui-modes--line-content-position` (первая непробельная
   позиция строки), и обе функции используют её для чтения свойств и
   ключа. Правка делается и коммитится в репозитории `vui-modes.el` со
   своими тестами; интеграционный тест `a2ui` проверяет навигацию и фолдинг
   в `Column`.

## 3. Поток данных и взаимодействие

1. `updateDataModel`/`updateComponents` меняют ревизию поверхности.
2. `a2ui-node` вызывает renderer `OrgView`, тот разрешает `text` и
   возвращает компонент `vui-modes--org-view` с ключом
   `(a2ui--widget-key 'org-view)`.
3. `vui-modes-org-view` берёт propertized-строку из кэша
   `vui-mode-propertize` (режим `org-mode`, `setup-fn` с опциональным
   `org-modern-mode`), режет на строки и оборачивает `vui-text` /
   `vui-newline` в `vui-vstack` с `:keymap`.
4. Команды keymap находят инстанс по `:key`, читают свойства строки в
   `point` (через первую непробельную позицию) и меняют локальное
   состояние `:collapsed`; VUI перерисовывает виджет.
5. Исходящих сообщений нет; dataModel не изменяется.

## 4. Изменения в существующем коде

- `a2ui-widgets.el`: `(require 'vui-modes)` и раздел `;;;; OrgView` с
  регистрацией компонента `OrgView` (без собственных функций проекции,
  кэша, keymap и defcustom).
- `a2ui.el`, `a2ui-pkg.el`, `a2ui-core.el`, `a2ui-render.el`,
  `a2ui-widgets.el`, `a2ui-transport-a2a.el`, `a2ui-transport-mcp.el`:
  `(vui-modes "0.1.0")` в `Package-Requires` (и в `define-package`).
- `test/run-tests.sh`: `VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"`,
  проверка наличия `vui-modes.el` и `-L "$VUI_MODES_DIR"` в обеих ветках.
- `test/a2ui-test.el`: новый раздел `;;; Mode widgets`, правка
  `a2ui-client-capabilities-inline-catalog` (поиск каталога по
  `catalogId`, а не `(aref inline 0)` — порядок каталогов теперь
  алфавитный) и `a2ui-widget-extensions-catalog-isolation`.
- `README.org`, `AGENTS.md`, `docs/testing.md`: зависимость
  `vui-modes.el` 0.1.0, `VUI_MODES_DIR` в командах, число тестов,
  упоминание `OrgView` в расширениях и ограничение зависимостей.
- `../vui-modes.el/vui-modes.el` и `../vui-modes.el/test/vui-modes-test.el`:
  правка из раздела 2.6 и два теста на отступы.

## 5. Тесты и приёмка

### 5.1. Соседний `vui-modes.el`

- `vui-modes-org-view-navigation-in-indented-container`: во `vui-vstack
  :indent 2` из двух `vui-modes-org-view` команды `n`/`p` переходят по
  заголовкам первого виджета и не выходят во второй.
- `vui-modes-org-view-toggle-from-indentation`: `TAB` при point на
  пробелах отступа перед заголовком сворачивает его.
- Его собственные гейты: `./test/run-tests.sh` (44 + 2 = 46 тестов) и
  compile gate без предупреждений с удалением `.elc`.

### 5.2. `a2ui.el`

Новые тесты (11, итог 307 + 11 = 318):

1. `a2ui-widget-vui-modes-dependency` — `vui-modes` загружается,
   `vui-modes-org-view`, `vui-modes-org-view-map`, `vui-mode-propertize`
   определены.
2. `a2ui-widget-org-view-renders-highlighted-org` — заголовки и тело
   рисуются, лица `org-level-1`/`org-level-2` сохранены.
3. `a2ui-widget-org-view-renders-data-model-binding` — `text` как
   `{"path": ...}`, обновление значения перерисовывает вывод.
4. `a2ui-widget-org-view-validates-required-text` — без `text` даёт
   `VALIDATION_ERROR` и маркер `invalid: root (OrgView)`.
5. `a2ui-widget-org-view-annotates-headings-and-body` — преамбула без
   пути, заголовки и тело несут `vui-modes-org-path`, заголовки —
   `vui-modes-org-heading`.
6. `a2ui-widget-org-view-folds-heading-with-tab` — `TAB` скрывает тело и
   ставит `…`, преамбула и соседний заголовок видны; dataModel не
   меняется, `a2ui-dispatch-action` не вызывается; повторный `TAB`
   разворачивает.
7. `a2ui-widget-org-view-folds-nested-heading` — вложенный заголовок
   сворачивается независимо; сворачивание родителя скрывает вложенный.
8. `a2ui-widget-org-view-navigation-stays-in-widget` — внутри `Column` из
   двух `OrgView` `n`/`p` ходят по заголовкам первого и не переходят во
   второй (проверяет правку из 2.6).
9. `a2ui-widget-org-view-keymap-keeps-base-keys` — `TAB`/`<tab>`/`n`/`p`
   принадлежат `vui-modes`, `q` → `vui-quit`, `g` →
   `a2ui--refresh-or-insert`, `C-c` в keymap виджета не занят.
10. `a2ui-widget-org-view-empty-text-renders-nothing` — пустой/пробельный
    текст не даёт ни текста Org, ни ошибки рендера.
11. `a2ui-widget-org-view-works-without-org-modern` — при
    `vui-modes-org-modern nil` подсветка и фолдинг работают.

Обновляемые тесты:

- `a2ui-widget-extensions-catalog-isolation`: `OrgView` входит в
  `a2ui-catalog-extensions` и отсутствует в стандартном каталоге;
  `a2ui-catalog-extensions` есть в `a2ui--inline-catalog-names`; в его
  inline-определении есть `OrgView` и нет `Badge`, `Progress`,
  `CodeBlock`.
- `a2ui-client-capabilities-inline-catalog`: каталог `sigcat` ищется по
  `catalogId`, а не по индексу 0.

### 5.3. Гейты `a2ui.el`

- `./test/run-tests.sh` — 0 unexpected; `./test/run-tests.sh | grep '^Ran'`
  и `grep -c '^(ert-deftest' test/a2ui-test.el` дают 318.
- Compile gate с `-L "$VUI_MODES_DIR"` и
  `byte-compile-error-on-warn t` без предупреждений; удалить `.elc`.
- `org-modern` не добавлен в зависимости; `Package-Requires` включает
  `(vui-modes "0.1.0")`.

## 6. Вне объёма

- Собственный движок проекции режимов в `a2ui.el` и его кэш/пул.
- Двусторонняя привязка, редактирование текста, `userAction`/`action` из
  виджета.
- Публичный API регистрации mode-виджетов для сторонних пакетов.
- Интеграция `CodeBlock` и будущих `DiffView` с `vui-modes`
  (отдельные задачи).
- Исправление `vui-modes--diff-chunk-at` для отступов (не входит в
  OrgView).
