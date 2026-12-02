> [!WARNING]
> **Не финальная версия:** код работоспособен, но содержит мелкие недочеты и требует доработки (в ближайшем будущем будут выкладываться обновления)
# DXGI-Capture-DirectX_11 (`dx11sc.ahk`)

высокопроизводительная библиотека на **AutoHotkey v1.1 (x64)**, объединяющая захват экрана через **DXGI Desktop Duplication API (DirectX 11)** и низкоуровневое ядро микросекундных таймингов и аппаратного ввода (`SendInput`).

Разработана для мониторов с высокой частотой обновления (165–240+ Гц, включая сверхширокие форматы вроде `5120x1440`) и задач с жесткими требованиями к минимальной задержке отклика в динамичных играх.

## ключевые особенности
* **прямой доступ к видеопамяти (Zero-Overhead):** Работает напрямую через COM-интерфейсы `d3d11.dll` и `dxgi.dll` (`ID3D11Device`, `IDXGIOutputDuplication`, `CopySubresourceRegion`) без медленного GDI+.
* **умный конвейер и авто-кэш по QPC:** Время жизни кэша рассчитывается через `QueryPerformanceCounter`. Метод `GetTargetStrip` считывает герцовку монитора (`RefreshHz`) и вычисляет оптимальный `AutoCacheMs` (~60% от времени кадра).
* **пакетное сканирование и тайлинг:**
  * `ScanShieldStripFast` — сканирует горизонтальную линию `StripW × 1` за один `Map` с фильтром от случайных бликов (`minHits`).
  * `ScanZones` — упаковывает несколько независимых областей поиска в единую `staging`-текстуру за один захват кадра.
  * `FindPixel` — разбивает крупные области на плитки под размер буфера (`MaxW × MaxH`) и работает на стыке нескольких дисплеев.
* **адаптивное масштабирование (`GetTargetStrip`):** Вычисляет координаты полосы относительно клиентской области окна (масштабируя от эталонного `1440p` под любое разрешение) и автоматически переключает дубликатор при переносе окна на другой монитор.
* **полное самовосстановление:** Встроенная проверка совместимости vtable (`SelfTest`), автовосстановление дубликатора при `ACCESS_LOST` (`0x887A0022`) и пересоздание D3D11-устройства при сбросе драйвера (`0x887A0005` / `0x887A0007`).
* **низкоуровневое ядро ввода и таймингов (`InitCore`):**
  * повышает приоритет процесса до `High` и переводит системный таймер Windows в режим `0.5 мс` через `NtSetTimerResolution(5000)`.
  * реализует гибридное микросекундное ожидание `DXGI_DelayUs(us)` (комбинация `NtDelayExecution` + spin-lock по QPC).
  * предварительно выделяет буферы структур `INPUT` в памяти (`GlobalAlloc`) для мгновенной отправки скан-кодов (`F9` — `0x43`, `5` — `0x06`) с флагом `KEY_IGNORE` (`0xFFC3D44F`).

## системные требования
* **ОС:** Windows 10 / Windows 11
* **AutoHotkey:** версия `1.1.37.2` или выше (**обязательно x64**)
* видеокарта с поддержкой DirectX 11

## быстрый старт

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

## справочник API

### класс `DXGICapture` — инициализация и управление
* `MakeDpiAware()` — устанавливает `DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2` (`-4`) для работы в реальных экранных координатах
* `new DXGICapture(OutputIndex := 0, MaxW := 256, MaxH := 64)` — создает устройство D3D11, staging-текстуру `DXGI_FORMAT_B8G8R8A8_UNORM` и опрашивает видеовыходы
* `SelfTest()` — проверяет инициализацию и соответствие смещений vtable текущей сборке Windows
* `Configure(params)` — очищает кэш и применяет настройки (`TimeoutMs`, `CacheMs`, `StripW`, `IgnoreCursor`, `DefaultVariation`, `OutputIndex`)
* `EnsureReady(retries := 12, delayMs := 1)` — проверяет или восстанавливает дубликатор и сбрасывает устаревший буфер (`FlushFrame`)
* `SetMaxSize(w, h)` / `FlushFrame()` / `ClearCache()` / `ReleaseAllDups()` — управление буфером, кэшем и освобождение COM-интерфейсов

### класс `DXGICapture` — поиск и сканирование
* `GetTargetStrip(hwnd, ByRef outX, ByRef outY, ByRef outW)` — вычисляет координаты и ширину полосы для окна `hwnd` (`0` = активное окно), определяет монитор, рассчитывает `RefreshHz` / `AutoCacheMs` и при необходимости переключает `OutputIndex`
* `ScanShieldStripFast(X1, Y1, minHits := 2)` — сканирует линию `StripW × 1` на наличие цветов из `ShieldColors` с фильтром бликов `minHits`. Возвращает ID цвета (`1`/`2`), `0` или `-1`
* `FindPixel(x1, y1, x2, y2, color, variation := "", step := "")` — ищет первый пиксель заданного цвета в области (поддерживает тайлинг и мультимониторность). Возвращает `{x, y}`, `0` или `-1`
* `Scan(X1, Y1, W, H, TargetRGB, Variation := 48, TimeoutMs := 1, Step := 1)` — упрощенная обертка над `FindPixel`, возвращающая `1` или `0`
* `ScanZones(zones, TimeoutMs := 4, Step := 4)` — проверяет массив зон `[{name, x, y, w, h, color, var}, ...]` за один захват кадра. Возвращает `name` первой сработавшей зоны или `""`

### глобальные функции ядра (тайминги и SendInput)
* `InitCore()` — кэширует адреса WinAPI-функций (`GetProcAddress`), ставит приоритет `High`, включает системный таймер `0.5 мс` и подготавливает буферы `pF9Down`, `pF9Up`, `pCombo`
* `CleanupAll()` — отжимает `F9`, возвращает стандартное разрешение системного таймера Windows и освобождает интерфейсы `DXGI`
* `SendInputBuf(p, n)` — отправляет `n` структур `INPUT` из предзаполненного буфера `p`
* `FillKey(addr, scan, isUp)` — записывает структуру `INPUT_KEYBOARD` по адресу `addr` с указанным скан-кодом и флагом `KEY_IGNORE` (`0xFFC3D44F`)
* `DXGI_DelayUs(us)` — гибридная сверхточная пауза в микросекундах (`NtDelayExecution` при > 2 мс + spin-lock по QPC)
* `NtDelayUs(us)` / `NowQPC()` / `QPC(ByRef t)` / `MsSince(t0)` — вспомогательные функции для замеров времени через QPC и нативных задержек `ntdll`
