> [!WARNING]
> **Не финальная версия:** код работоспособен, но содержит мелкие недочеты и требует доработки (в ближайшем будущем будут выкладываться обновления)

# DXGI-Capture-DirectX_11 (`dx11sc.ahk`)

Высокопроизводительная библиотека на **AutoHotkey v1.1 (x64)**, объединяющая захват экрана через **DXGI Desktop Duplication API (DirectX 11)** и низкоуровневое ядро микросекундных таймингов и аппаратного ввода (`SendInput`).

Разработана для мониторов с высокой частотой обновления (165–240+ Гц, включая сверхширокие форматы вроде `5120x1440`) и задач с жёсткими требованиями к минимальной задержке отклика в динамичных играх.

---

## Содержание

- [Ключевые особенности](#ключевые-особенности)
- [Системные требования](#системные-требования)
- [Быстрый старт](#быстрый-старт)
- [Справочник API](#справочник-api)
  - [Класс `DXGICapture` — инициализация и управление](#класс-dxgicapture--инициализация-и-управление)
  - [Класс `DXGICapture` — поиск и сканирование](#класс-dxgicapture--поиск-и-сканирование)
  - [Глобальные функции ядра (тайминги и SendInput)](#глобальные-функции-ядра-тайминги-и-sendinput)
- [Известные проблемы и TODO](#известные-проблемы-и-todo)
- [Roadmap](#roadmap)
- [Changelog](#changelog)
- [Лицензия](#лицензия)

---

## Ключевые особенности

* **Прямой доступ к видеопамяти (Zero-Overhead):** работает напрямую через COM-интерфейсы `d3d11.dll` и `dxgi.dll` (`ID3D11Device`, `IDXGIOutputDuplication`, `CopySubresourceRegion`) без медленного GDI+.
* **Умный конвейер и авто-кэш по QPC:** время жизни кэша рассчитывается через `QueryPerformanceCounter`. Метод `GetTargetStrip` считывает герцовку монитора (`RefreshHz`) и вычисляет оптимальный `AutoCacheMs` (~60% от времени кадра).
* **Пакетное сканирование и тайлинг:**
  * `ScanShieldStripFast` — сканирует горизонтальную линию `StripW × 1` за один `Map` с фильтром от случайных бликов (`minHits`).
  * `ScanZones` — упаковывает несколько независимых областей поиска в единую `staging`-текстуру за один захват кадра.
  * `FindPixel` — разбивает крупные области на плитки под размер буфера (`MaxW × MaxH`) и работает на стыке нескольких дисплеев.
* **Адаптивное масштабирование (`GetTargetStrip`):** вычисляет координаты полосы относительно клиентской области окна (масштабируя от эталонного `1440p` под любое разрешение) и автоматически переключает дубликатор при переносе окна на другой монитор.
* **Полное самовосстановление:** встроенная проверка совместимости vtable (`SelfTest`), автовосстановление дубликатора при `ACCESS_LOST` (`0x887A0022`) и пересоздание D3D11-устройства при сбросе драйвера (`0x887A0005` / `0x887A0007`).
* **Низкоуровневое ядро ввода и таймингов (`InitCore`):**
  * повышает приоритет процесса до `High` и переводит системный таймер Windows в режим `0.5 мс` через `NtSetTimerResolution(5000)`.
  * реализует гибридное микросекундное ожидание `DXGI_DelayUs(us)` (комбинация `NtDelayExecution` + spin-lock по QPC).
  * предварительно выделяет буферы структур `INPUT` в памяти (`GlobalAlloc`) для мгновенной отправки скан-кодов (`F9` — `0x43`, `5` — `0x06`) с флагом `KEY_IGNORE` (`0xFFC3D44F`).

---

## Системные требования

* **ОС:** Windows 10 / Windows 11
* **AutoHotkey:** версия `1.1.37.2` или выше (**обязательно x64**)
* Видеокарта с поддержкой DirectX 11

---

## Быстрый старт

```autohotkey
#Include dx11sc.ahk

; 1. Monitor DPI Awareness и инициализирует ядро таймингов/ввода
MakeDpiAware()
InitCore()

; регистрируем очистку ресурсов при выходе из скрипта
OnExit("CleanupAll")

; 2. инициализация DXGI: (OutputIndex, MaxW, MaxH)
DXGI := new DXGICapture(0, 256, 64)

if (!DXGI.ok || !DXGI.SelfTest()) {
    MsgBox, % "ошибка инициализации DXGI: " DXGI.LastError
    ExitApp
}

; конфигурация под боевой режим (без ожидания нового кадра и кэша)
DXGI.Configure({TimeoutMs: 0, CacheMs: 0, StripW: 176, IgnoreCursor: 1})
if (!DXGI.EnsureReady()) {
    MsgBox, % "не удалось запустить дубликатор: " DXGI.LastError
    ExitApp
}

; 3. автопривязка к активному окну и сканирование полосы
if (DXGI.GetTargetStrip(0, stripX, stripY, stripW)) {
    shieldType := DXGI.ScanShieldStripFast(stripX, stripY, 2)
    if (shieldType > 0) {
        ; отправка предзаполненного комбо-буфера (F9 Down + Key5 Down/Up)
        SendInputBuf(pCombo, 3)
        DXGI_DelayUs(1500) ; точная пауза 1.5 мс
        SendInputBuf(pF9Up, 1)
    }
}
```

## Справочник API

### Класс DXGICapture — инициализация и управление

- `MakeDpiAware()` — устанавливает `DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2` (`-4`) для работы в реальных экранных координатах.
- `new DXGICapture(OutputIndex := 0, MaxW := 256, MaxH := 64)` — создаёт устройство D3D11, staging-текстуру `DXGI_FORMAT_B8G8R8A8_UNORM` и опрашивает видеовыходы.
- `SelfTest()` — проверяет инициализацию и соответствие смещений vtable текущей сборке Windows.
- `Configure(params)` — очищает кэш и применяет настройки (`TimeoutMs`, `CacheMs`, `StripW`, `IgnoreCursor`, `DefaultVariation`, `OutputIndex`).
- `EnsureReady(retries := 12, delayMs := 1)` — проверяет или восстанавливает дубликатор и сбрасывает устаревший буфер (`FlushFrame`).
- `SetMaxSize(w, h)` / `FlushFrame()` / `ClearCache()` / `ReleaseAllDups()` — управление буфером, кэшем и освобождение COM-интерфейсов.

### Класс DXGICapture — поиск и сканирование

- `GetTargetStrip(hwnd, ByRef outX, ByRef outY, ByRef outW)` — вычисляет координаты и ширину полосы для окна `hwnd` (`0` = активное окно), определяет монитор, рассчитывает `RefreshHz` / `AutoCacheMs` и при необходимости переключает `OutputIndex`.
- `ScanShieldStripFast(X1, Y1, minHits := 2)` — сканирует линию `StripW × 1` на наличие цветов из `ShieldColors` с фильтром бликов `minHits`. Возвращает ID цвета (`1`/`2`), `0` или `-1`.
- `FindPixel(x1, y1, x2, y2, color, variation := "", step := "")` — ищет первый пиксель заданного цвета в области (поддерживает тайлинг и мультимониторность). Возвращает `{x, y}`, `0` или `-1`.
- `Scan(X1, Y1, W, H, TargetRGB, Variation := 48, TimeoutMs := 1, Step := 1)` — упрощённая обёртка над `FindPixel`, возвращающая `1` или `0`.
- `ScanZones(zones, TimeoutMs := 4, Step := 4)` — проверяет массив зон `[{name, x, y, w, h, color, var}, ...]` за один захват кадра. Возвращает `name` первой сработавшей зоны или `""`.

### Глобальные функции ядра (тайминги и SendInput)

- `InitCore()` — кэширует адреса WinAPI-функций (`GetProcAddress`), ставит приоритет `High`, включает системный таймер `0.5 мс` и подготавливает буферы `pF9Down`, `pF9Up`, `pCombo`.
- `CleanupAll()` — отжимает `F9`, возвращает стандартное разрешение системного таймера Windows и освобождает интерфейсы `DXGI`.
- `SendInputBuf(p, n)` — отправляет `n` структур `INPUT` из предзаполненного буфера `p`.
- `FillKey(addr, scan, isUp)` — записывает структуру `INPUT_KEYBOARD` по адресу `addr` с указанным скан-кодом и флагом `KEY_IGNORE` (`0xFFC3D44F`).
- `DXGI_DelayUs(us)` — гибридная сверхточная пауза в микросекундах (`NtDelayExecution` при > 2 мс + spin-lock по QPC).
- `NtDelayUs(us)` / `NowQPC()` / `QPC(ByRef t)` / `MsSince(t0)` — вспомогательные функции для замеров времени через QPC и нативных задержек `ntdll`.

---

## Пример использования: AutoLimb

Ниже — упрощённый боевой цикл, демонстрирующий реальное применение библиотеки. **Не production-ready:** см. комментарии в коде и раздел «Известные проблемы».

```autohotkey
AutoLimb:
{
    if (AutoLimb_Running || IsChatActive || !A_IsAdmin)
        return

    AutoLimb_Running := true

    tDetect     := 0
    tShootStart := 0
    tShieldGone := 0
    tGoneStart  := 0
    shotBursts  := 0
    sawPurple   := false
    shooting    := false
    errCount    := 0

    DllCall("QueryPerformanceFrequency", "Int64*", qpf)
    goneTicks := Round(8 * (qpf ? qpf : 10000000) / 1000)   ; 8 мс

    targetHwnd := WinExist("ahk_exe Warframe.x64.exe")

    DXGI.Configure({"TimeoutMs": 0, "CacheMs": 0, "IgnoreCursor": 1})

    if (!DXGI.GetTargetStrip(targetHwnd, stripX, stripY, stripW)) {
        WriteLog("AutoLimb: GetTargetStrip fail (" DXGI.LastError ")")
        AutoLimb_Running := false
        return
    }

    if (!DXGI.EnsureReady()) {
        WriteLog("AutoLimb: dxgi init fail (" DXGI.LastError ")")
        AutoLimb_Running := false
        return
    }

    comboHoldUs := Round(DXGI.FrameMs * 2 * 1000)

    While GetKeyState(AutoLimbKey, "P")
    {
        if (IsChatActive)
            break
        if (DllCall(FnGetForegroundWindow, "Ptr") != targetHwnd)
            break

        state := DXGI.ScanShieldStripFast(stripX, stripY, 2)

        if (state = -1) {
            errCount++
            if (errCount > 30) {
                WriteLog("AutoLimb: abort due to DXGI errors (" DXGI.LastError ")")
                break
            }
            NtDelayUs(1500)
            continue
        }
        errCount := 0

        if (state = 1 || state = 2)
        {
            ; цвет есть: таймер отсутствия сброшен (сбрасывается и при state = 2)
            if (!tDetect)
                QPC(tDetect)
            QPC(tShieldGone)
            tGoneStart := 0

            if (isHost = 2) {
                ; клиент: только удержание F9, без "5"
                if (state = 1)
                    sawPurple := true

                if (!shooting) {
                    shooting := true
                    shotBursts++
                    if (!tShootStart)
                        QPC(tShootStart)
                    SendInputBuf(pF9Down, 1)
                }
            }
            else {
                if (state = 1) {
                    ; хост + фиолетовый: комбо F9 down + 5 down + 5 up одним SendInput
                    sawPurple := true
                    if (!shooting) {
                        SendInputBuf(pCombo, 3)
                        shotBursts++
                        if (!tShootStart)
                            QPC(tShootStart)
                        NtDelayUs(comboHoldUs)        ; 1–2 кадра удержания
                        SendInputBuf(pF9Up, 1)
                        DXGI.ClearCache()             ; следующий кадр — заново
                    }
                }
                else if (state = 2) {
                    ; хост + розовый: удержание F9 до исчезновения цвета
                    if (!shooting) {
                        shooting := true
                        shotBursts++
                        if (!tShootStart)
                            QPC(tShootStart)
                        SendInputBuf(pF9Down, 1)
                    }
                }
            }
        }
        else
        {
            QPC(tNow)
            if (!tGoneStart)
                tGoneStart := tNow

            if (shooting && (tNow - tGoneStart) >= goneTicks) {
                SendInputBuf(pF9Up, 1)
                shooting := false
                tLastShot := tNow
                tGoneStart := 0
            }
        }

        if (DXGI.LastGrabStatus = 2)
            NtDelayUs(500)                            ; кадр не менялся
    }

    SendInputBuf(pF9Up, 1)                            ; гарантированный отпуск F9
    DXGI.ClearCache()                                 ; дубликатор оставляем живым

    if (sawPurple && tDetect) {
        ShieldIndex := (ShieldIndex ? ShieldIndex : 0) + 1
        reactMs := tShootStart ? MeasureTime(tDetect, tShootStart) : 0
        breakMs := (tShootStart && tShieldGone) ? MeasureTime(tShootStart, tShieldGone) : 0
        totalMs := tShieldGone ? MeasureTime(tDetect, tShieldGone) : 0
        WriteLog("AutoShield [#" ShieldIndex " | host=" isHost "]: react=" reactMs "ms -> break=" breakMs "ms (total=" totalMs "ms, bursts=" shotBursts ")")
    }

    AutoLimb_Running := false
    return
}
```
**Что демонстрирует пример:**

- Полный жизненный цикл: `Configure` → `GetTargetStrip` → `EnsureReady` → цикл `ScanShieldStripFast` → гарантированный `SendInputBuf(pF9Up, 1)`.
- Обработка ошибок: счётчик `errCount` с порогом 30 и логом.
- Разделение хост/клиент (`isHost = 2`) — библиотека не навязывает одну стратегию.
- Использование `LastGrabStatus = 2` → `NtDelayUs(500)` — ровно тот паттерн, для которого поле и задумывалось.
- Тайминги через QPC (`goneTicks`), а не `Sleep`.
- `DXGI.ClearCache()` после комбо — чтобы следующий кадр читался заново, а не из кэша.

**Что стоит поправить перед публикацией (TODO для примера):**

- [ ] Унифицировать QPC: в ветке `else` используется прямой `DllCall("QueryPerformanceCounter", ...)`, в остальных — обёртка `QPC()`. Выбрать один стиль.
- [ ] Рассинхрон `goneTicks` / комментария: `goneTicks` считается от 8 мс, а в комментарии осталось `>= 14`. Либо пересчитать под 14 мс, либо поправить комментарий.
- [ ] `tLastShot` присваивается, но нигде не используется — убрать или показать применение.
- [ ] `tShootStart` / `tShieldGone` инициализируются нулём; `0` означает «не было». Добавить комментарий, чтобы читатель не принял за баг.
- [ ] `ShieldIndex` — убедиться, что переменная объявлена (`global ShieldIndex` или `IsSet`).
- [ ] `comboHoldUs` зависит от `DXGI.FrameMs`; если `GetTargetStrip` не вызвался, `FrameMs` останется дефолтным 16.67. Проверить `DXGI.FrameMs > 0` или захардкодить безопасное значение.
- [ ] `FnGetForegroundWindow` требует `InitCore()` — добавить комментарий или явный вызов.
- [ ] `isHost` — глобальная переменная, нигде в примере не объявлена. Добавить комментарий или передавать параметром.

## Известные проблемы и TODO

Ниже — перечень проблем, найденных при ревью кода, с приоритетом исправления.

### Приоритет 1 — критические

- [ ] **`_CopyRegion` → рефакторинг на `try/finally`:** `ObjRelease(pTex2D)` на текущий момент стоит на всех путях выхода (включая успешный), но освобождение размазано по веткам. Обернуть тело функции в `try { ... } finally { ObjRelease(pTex2D) }`, чтобы гарантировать освобождение при любых будущих правках (новая ветка `return`, исключение, `throw`). Сейчас это **не утечка**, а страховка от регрессии.
- [ ] `_Grab` при `CacheMs = 0` и `TimeoutMs = 0`: ветка `if (this.frameValid && this.TimeoutMs = 0) return 0` делает недостижимым код повторной попытки с таймаутом 16 мс. При смене области сканирования в боевом режиме свежий кадр никогда не будет получен.
- [ ] `_RecreateAll`: после `_CreateStaging()` не проверяется возврат — при ошибке `_InitOutputs()` всё равно вызовется.

### Приоритет 2 — важные

- [ ] `_ScanShieldOnce` → `minHits`: счётчики `h1`/`h2` не сбрасываются при переходе между строками и после «промаха». При `h > 1` два пикселя в разных строках засчитываются как последовательные попадания — возможны ложные срабатывания. Варианты: сбрасывать счётчики при каждом «промахе» или требовать последовательных попаданий.
- [ ] `Critical On` в горячих путях: AHK v1 по умолчанию проверяет сообщения каждые 16 мс. При 6 мс/кадр это может добавлять джиттер. Рассмотреть `Critical 100` внутри `ScanShieldStripFast` / `FindPixel` (с осторожностью).
- [ ] `DXGI_ERROR_ACCESS_LOST` (`0x887A0022`): в `_HandleError` дубликатор освобождается и удаляется, но автоматического пересоздания нет — следующий `_EnsureDup` создаст его заново. При частых потерях доступа (полноэкранные игры) это даёт заметные задержки. Рассмотреть фоновое переподключение или счётчик попыток.

### Приоритет 3 — желательные

- [ ] `GetTargetStrip` → `AutoCacheMs`: `RefreshHz` берётся из `EnumDisplaySettingsW` (частота рабочего стола), а не игры. При оконном режиме без vsync или VRR/FreeSync значение может быть неоптимальным. Рекомендуется явно задавать `CacheMs` из главного скрипта.
- [ ] `FindPixel` → тайлинг и кэш: при `TimeoutMs = 0` и `CacheMs = 0` каждый тайл — отдельный `AcquireNextFrame`. Кэш между тайлами не переиспользуется (ключ включает координаты), что ведёт к пропуску пикселей в «несвежих» тайлах.
- [ ] `DXGI_DelayUs` → busy-wait: гибридный подход точен, но spin-lock сжигает CPU. При частых вызовах может сказаться на производительности системы и самого скрипта.
- [ ] `FillKey` → `dwExtraInfo = 0xFFC3D44F`: некоторые античиты могут помечать такие пакеты как подозрительные. Проверить совместимость.
- [ ] Типы указателей: в `_CreateDevice` `pDevice`/`pContext` объявлены как `UPtr*`, а используются как `Ptr`. Для x64 эквивалентно, но для читаемости стоит унифицировать.

---

## Roadmap

### v0.2 — стабилизация (ближайший релиз)

- [ ] `_CopyRegion`: переписать освобождение `pTex2D` через `try/finally` (рефакторинг, не баг).
- [ ] Починить логику `_Grab` при `CacheMs = 0` / `TimeoutMs = 0`.
- [ ] Добавить проверку возврата `_CreateStaging()` в `_RecreateAll`.
- [ ] Пересмотреть `minHits` в `_ScanShieldOnce` (сброс счётчиков).
- [ ] Добавить unit-тесты для `_ScanShieldOnce` и `_Grab` (на синтетических данных).

### v0.3 — производительность

- [ ] Замерить и минимизировать влияние `Critical` в горячих путях.
- [ ] Добавить опцию `SpinWaitUs` для `DXGI_DelayUs` (по умолчанию 0, чтобы не сжигать CPU).
- [ ] Переиспользовать кэш между тайлами в `FindPixel`.
- [ ] Добавить метрики: среднее время `AcquireNextFrame`, частота `WAIT_TIMEOUT`, частота `ACCESS_LOST`.

### v0.4 — надёжность

- [ ] Фоновое переподключение дубликатора при `ACCESS_LOST`.
- [ ] Счётчик и логирование ошибок `DEVICE_REMOVED` / `DEVICE_RESET`.
- [ ] Поддержка `IDXGIOutput5::DuplicateOutput1` (явное указание форматов) для Windows 10+.
- [ ] Документация по поведению на нескольких мониторах с разными DPI.

### v1.0 — стабильный API

- [ ] Заморозить публичный API (`Configure`, `EnsureReady`, `GetTargetStrip`, `ScanShieldStripFast`, `FindPixel`, `ScanZones`).
- [ ] Полное покрытие документацией (примеры для каждого метода).
- [ ] CI-сборка и проверка синтаксиса AHK.

---

## Changelog

### [Unreleased]

#### Added
- Раздел «Известные проблемы и TODO» с приоритетами.
- Раздел «Roadmap» с планами по версиям.
- Раздел «Changelog».

#### Fixed
- (пока пусто)

#### Changed
- (пока пусто)

#### Known issues
- `_CopyRegion`: освобождение `pTex2D` размазано по веткам — рекомендуется `try/finally` для защиты от регрессий (утечки на текущий момент нет).
- Недостижимая ветка повторной попытки в `_Grab` при `CacheMs = 0` / `TimeoutMs = 0`.
- Нет проверки возврата `_CreateStaging()` в `_RecreateAll`.
- `minHits` в `_ScanShieldOnce` не сбрасывается между строками.
- `Critical On` с интервалом 16 мс в горячих путях.
- `AutoCacheMs` на основе частоты рабочего стола, а не игры.
