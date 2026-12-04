; =============================================================================
;  dx11sc.ahk — захват экрана через DXGI Desktop Duplication + поиск цвета
;
;  ВЕРСИЯ : FIX-01 … FIX-15 (набор известных недочётов закрыт)
;  СРЕДА  : Win 10 / Win 11 (Win 8.1 — без крэша, FIX-08)
;           AutoHotkey 1.1.37.2 x64 (проверка версии в _Init не менялась)
;  ВЫХОД  : 5120x1440 @ 165 … 240+ Гц, боевой режим TimeoutMs = 0
;
;    MakeDpiAware()
;    InitCore()
;    DXGI := new DXGICapture(0, 176, 64)                  ; 3 аргумента
;    DXGI.ok / DXGI.SelfTest() / DXGI.LastError / DXGI.LastGrabStatus
;    DXGI.FrameMs / DXGI.StripW / DXGI.TimeoutMs / DXGI.CacheMs
;    DXGI.pDupl                                            ; if (!DXGI.pDupl)
;    DXGI.Configure({"TimeoutMs":0, "CacheMs":0, "IgnoreCursor":1})
;    DXGI.GetTargetStrip(hwnd, stripX, stripY, stripW)     ; ByRef + 1/0
;    DXGI.EnsureReady() / DXGI.EnsureReady(10, 5)
;    DXGI.InitDuplication()                                ; 0/1
;    DXGI.FlushFrame() / DXGI.ClearCache()
;    DXGI.ScanShieldStripFast(stripX, stripY, 2)           ; 0/1/2/-1
;    DXGI.Scan(2630, 825, 13, 15, 0xa3261b, 24, 1, 1)      ; 1/0
;    DXGI.ScanZones(zones, 0)                              ; ""/name
;    DXGI.ReleaseDupl() / DXGI.ReleaseAllDups()            ; ReleaseDupl — алиас
;    DXGI.GetHRErrorText()                                 ; ветка ошибки в _main
;
;  ---------------------------------------------------------------------------
;  НОВОЕ (добавлено, обратная совместимость полная)
;  ---------------------------------------------------------------------------
;    DXGI.SetScanLimits(maxW, maxH)   ; один большой staging вместо плиток
;    DXGI.PixelSearch(x1,y1,x2,y2,color,var,step)  ; сигнатура AHK PixelSearch
;    DXGI.ScanStrip(x, y, color, var, toMs, step)
;
;  ---------------------------------------------------------------------------
;  ИНДЕКС ПРАВОК
;  ---------------------------------------------------------------------------
;    FIX-01 _UnmapPixels не падает, если _Init умер до _CreateDevice
;    FIX-02 _CopyRegion(d,lx,ly,w,h,dstX,dstY:=0) — адресация по строкам staging
;    FIX-03 ScanZones: страницы, ОДИН кадр, произвольные зоны, ScanZones(zones,0)
;    FIX-04 timeoutMs — параметром; this.TimeoutMs больше НИКОГДА не пишется
;    FIX-05 _ScanShieldOnce реально использует step
;    FIX-06 FlushFrame обрабатывает ошибку _Acquire (-1)
;    FIX-07 REF_* -> поля объекта + Configure({RefH,RefW,RefY,RefDX})
;    FIX-08 MakeDpiAware: fallback -3 (Win 8.1)
;    FIX-09 явная инициализация COM/буферов в __New; LastError вместо молчания
;    FIX-10 алиасы старого API (_main не правим)
;    FIX-11 Scan не отказывает при W>MaxW || H>MaxH — FindPixel сам режет
;    FIX-12 SetScanLimits(maxW,maxH) с проверкой лимита D3D11
;    FIX-13 ScanZones режет зону по x при cw>MaxW (а не обрезает — не теряем данные)
;    FIX-14 PixelSearch — сигнатура AHK
;    FIX-15 SetMaxSize защищён от гигантских значений (+ откат при сбое)
; =============================================================================


; [FIX-08] SetThreadDpiAwarenessContext есть только с Win10.
; -4 = PER_MONITOR_AWARE_V2, -3 = PER_MONITOR_AWARE (Win 8.1 — бережём).
MakeDpiAware() {
    try {
        if !DllCall("SetThreadDpiAwarenessContext", "Ptr", -4, "Ptr")
            DllCall("SetThreadDpiAwarenessContext", "Ptr", -3, "Ptr")
    }
}


class DXGICapture {

    __New(OutputIndex := 0, MaxW := 256, MaxH := 64) {
        ; [FIX-09] ВСЕ COM-поля и указатели на vtable «обнулены» ДО _Init.
        ; раньше при падении _Init (A_PtrSize != 8 / старая версия AHK) поля
        ; оставались "" (пустая строка), и __Delete -> _UnmapPixels ->
        ; DllCall("", ...) ронял скрипт - теперь это числовые нули
        this.pDevice     := 0
        this.pContext    := 0
        this.pStagingTex := 0
        this.fnMap       := 0
        this.fnUnmap     := 0
        this.fnCopy      := 0
        this.pDupl       := 0
        this.fnAcquire   := 0
        this.fnRelease   := 0

        this.TimeoutMs        := 4         ; мс ожидания кадра (боевой режим: 0)
        this.DefaultStep      := 1
        this.DefaultVariation := 48
        this.CacheMs          := 0         ; 0 = кэш выключен (боевой режим)
        this.IgnoreCursor     := 0
        this.StripW           := 176
        this.RefreshHz        := 60        ; заполняется GetTargetStrip
        this.FrameMs          := 16.67
        this.AutoCacheMs      := 0         ; ~60% времени кадра монитора

        ; [FIX-07] эталонные размеры полосы (были static REF_* в GetTargetStrip,
        ; т.е. жёстко под мой 5120x1440). теперь это поля и их можно менять
        ; через Configure({RefH:1080, RefW:132, RefY:70, RefDX:-60})
        this.RefH  := 1440
        this.RefW  := 176
        this.RefY  := 97
        this.RefDX := -87

        ; два цвета : 1 = фиолетовый 0xB300FF, 2 = розовый 0xFF00D2
        this.ShieldColors := [{id: 1, rgb: 0xB300FF, tol: 24}, {id: 2, rgb: 0xFF00D2, tol: 16}]

        this.OutputIndex     := OutputIndex
        this.MaxW            := MaxW
        this.MaxH            := MaxH
        this.ScreenW         := 0
        this.ScreenH         := 0
        this.LastResult      := 0
        this.LastX           := 0
        this.LastY           := 0
        this.LastError       := ""
        this.ok              := 0
        this.mapped          := 0
        this.MapPtr          := 0
        this.MapPitch        := 0
        this.frameValid      := 0              ; 1 = в staging лежат валидные данные
        this.CacheKey        := ""
        this.CacheTick       := 0              ; QPC-тик
        this.Protected       := 0
        this.PointerVisible  := 0
        this.PointerX        := 0
        this.PointerY        := 0
        this.LastPresentTime := 0          ; LastPresentTime из DXGI_OUTDUPL_FRAME_INFO
        this.LastGrabStatus  := 0          ; 1 свежий / 2 кэш / 0 нет данных / -1 ошибка
        this.dups            := {}
        this.outputs         := []
        this.qpcFreq         := 1

        this.vtMap        := 14
        this.vtUnmap      := 15
        this.vtCopy       := 46
        this.vtCreateTex  := 5
        this.vtGetAdapter := 6
        this.vtEnumOutput := 7
        this.vtOutDesc    := 7
        this.vtDupOutput  := 22
        this.vtAcquire    := 8
        this.vtRelease    := 14
        this.vtTexDesc    := 10

        this.ok := this._Init()
    }

    _Init() {
        if (A_PtrSize != 8) {
            this.LastError := "DXGICapture: требуется AutoHotkey x64"
            return 0
        }
        if (SubStr(A_AhkVersion, 1, 6) < "1.1.37") {
            this.LastError := "DXGICapture: нужен AutoHotkey 1.1.37.2+ (запущено " A_AhkVersion ")"
            return 0
        }

        DllCall("LoadLibrary", "Str", "d3d11.dll", "Ptr")
        DllCall("LoadLibrary", "Str", "dxgi.dll", "Ptr")

        if (!this._CreateDevice())
            return 0
        if (!this._CreateStaging())
            return 0
        this._InitBuffers()
        if (!this._InitOutputs())
            return 0
        return 1
    }

    _CreateDevice() {
        pDevice := 0, pContext := 0, FL := 0
        hr := DllCall("d3d11\D3D11CreateDevice", "Ptr", 0, "Int", 1, "Ptr", 0, "UInt", 0
            , "Ptr", 0, "UInt", 0, "UInt", 7, "UPtr*", pDevice, "UInt*", FL
            , "UPtr*", pContext, "Int")
        if (hr != 0 || !pDevice || !pContext) {
            this.LastError := "D3D11CreateDevice: 0x" . this._Hex(hr)
            return 0
        }
        this.pDevice := pDevice
        this.pContext := pContext
        this.FeatureLevel := FL

        vCtx := NumGet(pContext + 0, "UPtr")
        this.fnMap   := NumGet(vCtx + this.vtMap   * A_PtrSize, "UPtr")
        this.fnUnmap := NumGet(vCtx + this.vtUnmap * A_PtrSize, "UPtr")
        this.fnCopy  := NumGet(vCtx + this.vtCopy  * A_PtrSize, "UPtr")
        return 1
    }

    _CreateStaging() {
        if (!this.pDevice) {
            this.LastError := "_CreateStaging: устройство не создано"
            return 0
        }
        VarSetCapacity(Desc, 44, 0)
        NumPut(this.MaxW, Desc, 0, "UInt")
        NumPut(this.MaxH, Desc, 4, "UInt")
        NumPut(1, Desc, 8, "UInt")
        NumPut(1, Desc, 12, "UInt")
        NumPut(87, Desc, 16, "UInt")      ; DXGI_FORMAT_B8G8R8A8_UNORM
        NumPut(1, Desc, 20, "UInt")
        NumPut(3, Desc, 28, "UInt")       ; D3D11_USAGE_STAGING
        NumPut(0x20000, Desc, 36, "UInt") ; D3D11_CPU_ACCESS_READ

        pStagingTex := 0
        hr := DllCall(NumGet(NumGet(this.pDevice + 0) + this.vtCreateTex * A_PtrSize)
            , "Ptr", this.pDevice, "Ptr", &Desc, "Ptr", 0, "UPtr*", pStagingTex, "Int")
        if (hr != 0 || !pStagingTex) {
            this.LastError := "CreateTexture2D: 0x" . this._Hex(hr)
            return 0
        }
        this.pStagingTex := pStagingTex
        return 1
    }

    _InitBuffers() {
        this.SetCapacity("Box", 24)
        this.pBox := this.GetAddress("Box")
        DllCall("RtlZeroMemory", "Ptr", this.pBox, "UPtr", 24)
        NumPut(1, this.pBox + 20, 0, "UInt")

        this.SetCapacity("MappedBuf", 16)
        this.pMappedBuf := this.GetAddress("MappedBuf")
        DllCall("RtlZeroMemory", "Ptr", this.pMappedBuf, "UPtr", 16)

        this.SetCapacity("FrameInfo", 56)
        this.pFrameInfo := this.GetAddress("FrameInfo")
        DllCall("RtlZeroMemory", "Ptr", this.pFrameInfo, "UPtr", 56)

        this.SetCapacity("TexDescBuf", 44)
        this.pTexDescBuf := this.GetAddress("TexDescBuf")

        this.SetCapacity("IID_Tex2D", 16)
        this.pIID_Tex2D := this.GetAddress("IID_Tex2D")
        DllCall("ole32\CLSIDFromString", "WStr", "{6f15aaf2-d208-4e89-9ab4-489535d34f9c}"
            , "Ptr", this.pIID_Tex2D)

        ; индекс 6 — это GetParent(IID, void**), GUID обязателен
        this.SetCapacity("IID_Adapter", 16)
        this.pIID_Adapter := this.GetAddress("IID_Adapter")
        DllCall("ole32\CLSIDFromString", "WStr", "{2411e7e1-12ac-4ccf-bd14-9798e8534dc0}"
            , "Ptr", this.pIID_Adapter)

        this.SetCapacity("QpcBuf", 8)
        this.pQpcBuf := this.GetAddress("QpcBuf")

        this.SetCapacity("DelayBuf", 8)
        this.pDelayBuf := this.GetAddress("DelayBuf")

        this.SetCapacity("DevModeBuf", 220)      ; DEVMODEW
        this.pDevModeBuf := this.GetAddress("DevModeBuf")

        this.SetCapacity("RectBuf", 16)          ; RECT
        this.pRectBuf := this.GetAddress("RectBuf")

        this.SetCapacity("PointBuf", 8)          ; POINT
        this.pPointBuf := this.GetAddress("PointBuf")

        DllCall("QueryPerformanceFrequency", "Int64*", freq)
        this.qpcFreq := freq ? freq : 1

        ; предвычисленные границы цветов щита
        this._scBounds := []
        for _, c in this.ShieldColors {
            tR := (c.rgb >> 16) & 0xFF
            tG := (c.rgb >> 8) & 0xFF
            tB := c.rgb & 0xFF
            this._scBounds.Push({id: c.id
                , minR: tR - c.tol, maxR: tR + c.tol
                , minG: tG - c.tol, maxG: tG + c.tol
                , minB: tB - c.tol, maxB: tB + c.tol})
        }
    }

    _InitOutputs() {
        this.outputs := []
        pDXGI := ComObjQuery(this.pDevice, "{54ec77fa-1377-44e6-8c32-88fd5f44c84c}")
        if (!pDXGI) {
            this.LastError := "IDXGIDevice: QI не удался"
            return 0
        }
        pAdapter := 0
        DllCall(NumGet(NumGet(pDXGI + 0) + this.vtGetAdapter * A_PtrSize)
            , "Ptr", pDXGI, "Ptr", this.pIID_Adapter, "UPtr*", pAdapter, "Int")
        ObjRelease(pDXGI)
        if (!pAdapter) {
            this.LastError := "адаптер не получен"
            return 0
        }

        Loop, 8 {
            i := A_Index - 1
            pOut := 0
            hr := DllCall(NumGet(NumGet(pAdapter + 0) + this.vtEnumOutput * A_PtrSize)
                , "Ptr", pAdapter, "UInt", i, "UPtr*", pOut, "Int")
            if (hr != 0 || !pOut)
                break

            VarSetCapacity(OD, 96, 0)            ; sizeof(DXGI_OUTPUT_DESC) x64
            hr := DllCall(NumGet(NumGet(pOut + 0) + this.vtOutDesc * A_PtrSize)
                , "Ptr", pOut, "Ptr", &OD, "Int")
            if (hr = 0) {
                o := {}
                o.idx      := i
                o.left     := NumGet(OD, 64, "Int")
                o.top      := NumGet(OD, 68, "Int")
                o.right    := NumGet(OD, 72, "Int")
                o.bottom   := NumGet(OD, 76, "Int")
                o.rotation := NumGet(OD, 84, "UInt")
                o.w        := o.right - o.left
                o.h        := o.bottom - o.top
                o.name     := StrGet(&OD, 32, "UTF-16")
                o.rotated  := (o.rotation != 1)
                if (o.w > 0 && o.h > 0)
                    this.outputs.Push(o)
            }
            ObjRelease(pOut)
        }
        ObjRelease(pAdapter)

        if (!this.outputs.Length()) {
            this.LastError := "видеовыходы не найдены"
            return 0
        }
        this.ScreenW := this.outputs[1].w
        this.ScreenH := this.outputs[1].h
        return 1
    }


    InitDuplication() {
        if (!this.pDevice)
            return 0
        d := this._EnsureDup(this.OutputIndex)
        return (d ? 1 : 0)
    }

    _EnsureDup(idx) {
        if (this.dups.HasKey(idx)) {
            d := this.dups[idx]
            if (d.pDupl)
                return d
            this._ReleaseDup(d)
        }
        d := this._CreateDuplication(idx)
        if (!d)
            return 0
        this.dups[idx] := d
        return d
    }

    _CreateDuplication(idx) {
        o := this._OutputByIndex(idx)
        if (!o)
            return 0

        pDXGI := ComObjQuery(this.pDevice, "{54ec77fa-1377-44e6-8c32-88fd5f44c84c}")
        if (!pDXGI)
            return 0
        pAdapter := 0
        DllCall(NumGet(NumGet(pDXGI + 0) + this.vtGetAdapter * A_PtrSize)
            , "Ptr", pDXGI, "Ptr", this.pIID_Adapter, "UPtr*", pAdapter, "Int")
        ObjRelease(pDXGI)
        if (!pAdapter)
            return 0

        pOut := 0
        hr := DllCall(NumGet(NumGet(pAdapter + 0) + this.vtEnumOutput * A_PtrSize)
            , "Ptr", pAdapter, "UInt", idx, "UPtr*", pOut, "Int")
        ObjRelease(pAdapter)
        if (hr != 0 || !pOut) {
            this.LastError := "EnumOutputs(" . idx . "): 0x" . this._Hex(hr)
            return 0
        }

        pOut1 := ComObjQuery(pOut, "{00cddea8-939b-4b83-a340-a685226666cc}")
        if (!pOut1) {
            ObjRelease(pOut)
            this.LastError := "IDXGIOutput1: QI не удался"
            return 0
        }

        pDupl := 0
        hr := DllCall(NumGet(NumGet(pOut1 + 0) + this.vtDupOutput * A_PtrSize)
            , "Ptr", pOut1, "Ptr", this.pDevice, "UPtr*", pDupl, "Int")
        if ((hr & 0xFFFFFFFF) = 0x80070005) {          ; E_ACCESSDENIED, одна повторная
            hr := DllCall(NumGet(NumGet(pOut1 + 0) + this.vtDupOutput * A_PtrSize)
                , "Ptr", pOut1, "Ptr", this.pDevice, "UPtr*", pDupl, "Int")
        }
        ObjRelease(pOut1)
        ObjRelease(pOut)

        if (hr != 0 || !pDupl) {
            this.LastError := "DuplicateOutput: 0x" . this._Hex(hr)
            return 0
        }

        d := {}
        d.idx       := idx
        d.pDupl     := pDupl
        d.fnAcq     := NumGet(NumGet(pDupl + 0) + this.vtAcquire * A_PtrSize)
        d.fnRel     := NumGet(NumGet(pDupl + 0) + this.vtRelease * A_PtrSize)
        d.frameHeld := 0
        d.pRes      := 0
        d.lastHR    := 0
        d.left      := o.left
        d.top       := o.top
        d.w         := o.w
        d.h         := o.h

        this.pDupl     := pDupl
        this.fnAcquire := d.fnAcq
        this.fnRelease := d.fnRel
        this.ScreenW   := o.w
        this.ScreenH   := o.h
        this.frameAcquired := 0
        return d
    }

    _ReleaseDup(d) {
        if (!d)
            return
        if (d.frameHeld) {
            if (d.pRes) {
                ObjRelease(d.pRes)
                d.pRes := 0
            }
            DllCall(d.fnRel, "Ptr", d.pDupl, "Int")
            d.frameHeld := 0
        }
        if (d.pDupl) {
            ObjRelease(d.pDupl)
            d.pDupl := 0
        }
    }

    ReleaseAllDups() {
        this._UnmapPixels()
        if (!IsObject(this.dups))            ; [FIX-09] __Delete частично собранного объекта
            this.dups := {}
        for idx, d in this.dups
            this._ReleaseDup(d)
        this.dups := {}
        this.pDupl := 0
        this.fnAcquire := 0
        this.fnRelease := 0
        this.frameAcquired := 0
        this.ClearCache()
    }

    ; [FIX-10] старое имя, которое зовёт _main.ahk: DXGI.ReleaseDupl()
    ReleaseDupl() {
        this.ReleaseAllDups()
    }

    ; [FIX-10] _main.ahk зовёт DXGI.GetHRErrorText() в ветке «dxgi init fail»
    ; такого метода не было - «unknown method» в момент ошибки.
    GetHRErrorText() {
        return this.LastError
    }

    _Acquire(d, timeoutMs) {
        ; 1 = кадр получен, 0 = нового кадра нет (WAIT_TIMEOUT), -1 = ошибка
        if (!d || !d.pDupl || !d.fnAcq)
            return -1
        if (d.frameHeld)
            this._ReleaseFrame(d)

        DllCall("RtlZeroMemory", "Ptr", this.pFrameInfo, "UPtr", 56)
        pRes := 0
        hr := DllCall(d.fnAcq, "Ptr", d.pDupl, "UInt", timeoutMs
            , "Ptr", this.pFrameInfo, "UPtr*", pRes, "Int")
        code := hr & 0xFFFFFFFF

        if (hr = 0 && pRes) {
            d.frameHeld := 1
            d.pRes := pRes
            d.lastHR := 0

            this.LastPresentTime := NumGet(this.pFrameInfo, 0, "Int64")
            this.Protected      := NumGet(this.pFrameInfo, 24, "Int")
            this.PointerVisible := NumGet(this.pFrameInfo, 40, "Int")
            this.PointerX       := NumGet(this.pFrameInfo, 32, "Int")
            this.PointerY       := NumGet(this.pFrameInfo, 36, "Int")
            return 1
        }

        if (pRes)
            ObjRelease(pRes)
        d.lastHR := code
        if (code = 0x887A0027)                 ; DXGI_ERROR_WAIT_TIMEOUT
            return 0
        return -1
    }

    _ReleaseFrame(d) {
        if (!d || !d.frameHeld)
            return
        if (d.pRes) {
            ObjRelease(d.pRes)
            d.pRes := 0
        }
        DllCall(d.fnRel, "Ptr", d.pDupl, "Int")
        d.frameHeld := 0
    }

    ; [FIX-02] добавлен dstY: страницы ScanZones кладут зоны в разные строки
    ; staging. все старые вызовы без dstY работают как раньше (dstY = 0)
    _CopyRegion(d, lx, ly, w, h, dstX, dstY := 0) {
        if (!d || !d.pRes || !this.pStagingTex)
            return 0

        pTex2D := 0
        DllCall(NumGet(NumGet(d.pRes + 0) + 0 * A_PtrSize)
            , "Ptr", d.pRes, "Ptr", this.pIID_Tex2D, "UPtr*", pTex2D, "Int")
        if (!pTex2D) {
            this.LastError := "ID3D11Texture2D: QI не удался"
            return 0
        }

        DllCall("RtlZeroMemory", "Ptr", this.pTexDescBuf, "UPtr", 44)
        if (DllCall(NumGet(NumGet(pTex2D + 0) + this.vtTexDesc * A_PtrSize)
                , "Ptr", pTex2D, "Ptr", this.pTexDescBuf, "Int") = 0) {
            fw := NumGet(this.pTexDescBuf, 0, "UInt")
            fh := NumGet(this.pTexDescBuf, 4, "UInt")
            if (fw > 0 && fh > 0 && (fw != d.w || fh != d.h)) {
                d.w := fw
                d.h := fh
                this.ScreenW := fw
                this.ScreenH := fh
            }
        }

        if (lx < 0 || ly < 0 || w <= 0 || h <= 0) {
            ObjRelease(pTex2D)
            return 0
        }
        if (lx + w > d.w || ly + h > d.h) {
            this.LastError := "область вне кадра выхода (" . d.w . "x" . d.h . ")"
            ObjRelease(pTex2D)
            return 0
        }
        ; [FIX-02] проверка по обеим осям staging; dstY по умолчанию 0
        if (dstX < 0 || (dstX + w) > this.MaxW || dstY < 0 || (dstY + h) > this.MaxH) {
            this.LastError := "плитка больше staging-текстуры (dst " . dstX . "," . dstY
                . " " . w . "x" . h . " > " . this.MaxW . "x" . this.MaxH . ")"
            ObjRelease(pTex2D)
            return 0
        }

        pBox := this.pBox
        NumPut(lx,      pBox + 0,  0, "UInt")
        NumPut(ly,      pBox + 4,  0, "UInt")
        NumPut(lx + w,  pBox + 12, 0, "UInt")
        NumPut(ly + h,  pBox + 16, 0, "UInt")

        ; [FIX-02] dstY уходит в CopySubresourceRegion (6-й аргумент)
        DllCall(this.fnCopy, "Ptr", this.pContext
            , "Ptr", this.pStagingTex, "UInt", 0, "UInt", dstX, "UInt", dstY, "UInt", 0
            , "Ptr", pTex2D, "UInt", 0, "Ptr", pBox)
        ObjRelease(pTex2D)

        this.frameValid := 1
        return 1
    }

    _MapPixels() {
        hr := DllCall(this.fnMap, "Ptr", this.pContext, "Ptr", this.pStagingTex
            , "UInt", 0, "UInt", 1, "UInt", 0, "Ptr", this.pMappedBuf, "Int")
        if (hr != 0) {
            this.LastError := "Map: 0x" . this._Hex(hr)
            return 0
        }
        this.MapPtr   := NumGet(this.pMappedBuf, 0, "Ptr")
        this.MapPitch := NumGet(this.pMappedBuf, A_PtrSize, "UInt")
        this.mapped   := 1
        return 1
    }

    ; [FIX-01] если _Init упал ДО _CreateDevice (A_PtrSize != 8 / старая версия
    ; AHK), fnUnmap/pContext не установлены. Раньше __Delete -> DllCall("", ...)
    ; = краш - теперь выход по !this.fnUnmap
    _UnmapPixels() {
        if (!this.mapped || !this.fnUnmap) {
            this.mapped := 0
            return
        }
        DllCall(this.fnUnmap, "Ptr", this.pContext, "Ptr", this.pStagingTex, "UInt", 0)
        this.mapped := 0
    }

    ;================ПОИСК================;
    ; [FIX-03] cursorCheck: координаты в _ScanBuffer — ЛОКАЛЬНЫЕ для плитки,
    ; а PointerX/PointerY — координаты выхода. проверка курсора имеет смысл
    ; только там, где x0/y0 уже в системе выхода (FindPixel). ScanZones
    ; передаёт 0 и не теряет пиксели из-за «сдвинутого» курсора
    _ScanBuffer(baseX, baseY, x0, y0, w, h, color, variation, step, cursorCheck := 1) {
        tR := (color >> 16) & 0xFF
        tG := (color >> 8) & 0xFF
        tB := color & 0xFF
        minR := tR - variation, maxR := tR + variation
        minG := tG - variation, maxG := tG + variation
        minB := tB - variation, maxB := tB + variation

        stepBytes := step * 4
        cols := (w - 1) // step + 1
        rows := (h - 1) // step + 1
        pData    := this.MapPtr
        rowPitch := this.MapPitch

        Loop, %rows% {
            row := A_Index - 1
            ptr := pData + (baseY + row * step) * rowPitch + baseX * 4
            Loop, %cols% {
                c := NumGet(ptr + 0, 0, "UInt")
                r := (c >> 16) & 0xFF
                if (r >= minR && r <= maxR) {
                    g := (c >> 8) & 0xFF
                    if (g >= minG && g <= maxG) {
                        b := c & 0xFF
                        if (b >= minB && b <= maxB) {
                            hx := x0 + (A_Index - 1) * step
                            hy := y0 + row * step
                            if (!this.IgnoreCursor || !cursorCheck || !this._IsCursorAt(hx, hy)) {
                                this.LastX := hx
                                this.LastY := hy
                                return 1
                            }
                        }
                    }
                }
                ptr += stepBytes
            }
        }
        return 0
    }

    ; [FIX-05] step реально применяется (раньше ptr += 4 было зашито)
    ; ВНИМАНИЕ: при step > 1 можно проскочить щит шириной 1–2 px (если не было вашнота)
    ; для боевого режима step = 1 (по умолчанию так и есть)
    _ScanShieldOnce(w, h, minHits, step := 1) {
        stepN := (step < 1) ? 1 : step
        stepBytes := stepN * 4
        cols := (w - 1) // stepN + 1

        pData    := this.MapPtr
        rowPitch := this.MapPitch
        c1 := this._scBounds[1]
        c2 := this._scBounds[2]
        h1 := 0, h2 := 0

        Loop, %h% {
            ptr := pData + (A_Index - 1) * rowPitch
            Loop, %cols% {
                c := NumGet(ptr + 0, 0, "UInt")
                r := (c >> 16) & 0xFF
                ; фиолетовый
                if (r >= c1.minR && r <= c1.maxR) {
                    g := (c >> 8) & 0xFF
                    if (g >= c1.minG && g <= c1.maxG) {
                        b := c & 0xFF
                        if (b >= c1.minB && b <= c1.maxB) {
                            h1++
                            if (h1 >= minHits)
                                return 1
                        }
                    }
                }
                ; розовый
                if (r >= c2.minR && r <= c2.maxR) {
                    g := (c >> 8) & 0xFF
                    if (g >= c2.minG && g <= c2.maxG) {
                        b := c & 0xFF
                        if (b >= c2.minB && b <= c2.maxB) {
                            h2++
                            if (h2 >= minHits)
                                return 2
                        }
                    }
                }
                ptr += stepBytes ;шаг
            }
        }
        return 0
    }

    _IsCursorAt(x, y) {
        if (!this.PointerVisible)
            return 0
        return (x >= this.PointerX - 24 && x <= this.PointerX + 24
             && y >= this.PointerY - 24 && y <= this.PointerY + 24)
    }

    ;================КОНВЕЙЕР С КЭШЕМ================;
    _GrabOnce(d, lx, ly, w, h, timeoutMs) {
        st := this._Acquire(d, timeoutMs)
        if (st != 1) {
            this._ReleaseFrame(d)
            return st
        }
        ok := this._CopyRegion(d, lx, ly, w, h, 0)
        this._ReleaseFrame(d)
        return (ok ? 1 : -1)
    }

    ; [FIX-04] timeoutMs приходит параметром (-1 = «из объекта»). правило одно
    ; на весь файл: toMs := (timeoutMs >= 0) ? timeoutMs : this.TimeoutMs
    ; this.TimeoutMs здесь только читается — перебоев с configure больше нет
    _Grab(d, lx, ly, w, h, timeoutMs := -1) {
        ; 1 = свежие данные, 2 = кэш (валидный), 0 = нет данных, -1 = ошибка
        key := d.idx . "|" . lx . "|" . ly . "|" . w . "|" . h
        toMs := (timeoutMs >= 0) ? timeoutMs : this.TimeoutMs

        ; кэш по QPC: при CacheMs = 0 ветка не работает
        if (this.CacheMs > 0 && this.frameValid && this.CacheKey = key) {
            if ((this._Now() - this.CacheTick) <= (this.CacheMs * this.qpcFreq / 1000)) {
                this.LastGrabStatus := 2
                return 2
            }
        }

        st := this._GrabOnce(d, lx, ly, w, h, toMs)
        if (st = 1) {
            this.CacheKey  := key
            this.CacheTick := this._Now()
            this.LastGrabStatus := 1
            return 1
        }
        if (st = -1) {
            this.frameValid := 0
            this.LastGrabStatus := -1
            this._HandleError(d, d.lastHR)
            return -1
        }

        if (this.frameValid && this.CacheKey = key) {
            this.CacheTick := this._Now()
            this.LastGrabStatus := 2
            return 2
        }
        if (this.frameValid && toMs = 0) {
            this.LastGrabStatus := 0
            return 0
        }
        ; данных для этой области ещё нет — одна попытка с бОльшим таймаутом
        st := this._GrabOnce(d, lx, ly, w, h, Max(toMs, 16))
        if (st = 1) {
            this.CacheKey  := key
            this.CacheTick := this._Now()
            this.LastGrabStatus := 1
            return 1
        }
        if (st = -1) {
            this.frameValid := 0
            this.LastGrabStatus := -1
            this._HandleError(d, d.lastHR)
            return -1
        }

        this.LastGrabStatus := 0
        this.LastError := "нет нового кадра"
        return 0
    }

    _HandleError(d, code) {
        if (code != 0)
            this.LastError := "DXGI: 0x" . this._Hex(code)
        if (code = 0x887A0022) {                       ; ACCESS_LOST
            this._ReleaseDup(d)
            if (this.dups.HasKey(d.idx))
                this.dups.Delete(d.idx)
            this.ClearCache()
            return
        }
        if (code = 0x887A0005 || code = 0x887A0007) {  ; DEVICE_REMOVED / RESET
            this._RecreateAll()
            return
        }
    }

    _RecreateAll() {
        this.ReleaseAllDups()
        if (this.pStagingTex) {
            ObjRelease(this.pStagingTex)
            this.pStagingTex := 0
        }
        if (this.pContext) {
            ObjRelease(this.pContext)
            this.pContext := 0
        }
        if (this.pDevice) {
            ObjRelease(this.pDevice)
            this.pDevice := 0
        }
        this.frameValid := 0
        if (!this._CreateDevice())
            return 0
        if (!this._CreateStaging())
            return 0
        this._InitOutputs()
        return 1
    }

    ClearCache() {
        this.CacheKey   := ""
        this.CacheTick  := 0
        this.frameValid := 0
    }

    ;================================;
    Configure(params := "") {
        this.ClearCache()
        if (!IsObject(params))
            return 1
        if (params.HasKey("TimeoutMs"))
            this.TimeoutMs := params.TimeoutMs
        if (params.HasKey("CacheMs"))
            this.CacheMs := params.CacheMs
        if (params.HasKey("StripW"))
            this.StripW := params.StripW
        if (params.HasKey("IgnoreCursor"))
            this.IgnoreCursor := params.IgnoreCursor
        if (params.HasKey("DefaultVariation"))
            this.DefaultVariation := params.DefaultVariation
        ; [FIX-07] геометрия полосы - больше не static
        if (params.HasKey("RefH"))
            this.RefH := params.RefH
        if (params.HasKey("RefW"))
            this.RefW := params.RefW
        if (params.HasKey("RefY"))
            this.RefY := params.RefY
        if (params.HasKey("RefDX"))
            this.RefDX := params.RefDX
        if (params.HasKey("OutputIndex")) {
            this.OutputIndex := params.OutputIndex
            this.ReleaseAllDups()
        }
        return 1
    }

    EnsureReady(retries := 12, delayMs := 1) {
        if (!this.ok)
            return 0
        if (this._EnsureDup(this.OutputIndex)) {
            this.FlushFrame()
            return 1
        }
        Loop, %retries% {
            this._Delay(delayMs)
            if (this._EnsureDup(this.OutputIndex)) {
                this.FlushFrame()
                return 1
            }
        }
        return 0
    }

    ; [FIX-04] timeoutMs — параметр (-1 = из объекта), step — параметр (FIX-05).
    ; _main зовёт ScanShieldStripFast(stripX, stripY, 2) - 3 аргумента, step=1
    ScanShieldStripFast(X1, Y1, minHits := 2, step := 1, timeoutMs := -1) {
        this.LastResult := 0
        if (!this.ok || !this.pStagingTex)
            return -1
        if (X1 < 0 || Y1 < 0)
            return 0
        if (minHits < 1)
            minHits := 1
        stepN := (step < 1) ? 1 : step
        toMs := (timeoutMs >= 0) ? timeoutMs : this.TimeoutMs

        o := this._OutputByIndex(this.OutputIndex)
        if (!o)
            return -1

        ; [FIX-09] если StripW больше staging - пишет причину
        ; (GetTargetStrip сам вызывает SetMaxSize, так что в бою этого не будет)
        w := this.StripW
        if (w <= 0) {
            this.LastError := "ScanShieldStripFast: StripW <= 0"
            return 0
        }
        if (w > this.MaxW) {
            this.LastError := "ScanShieldStripFast: StripW " w " > MaxW " this.MaxW "; читается только MaxW столбцов"
            w := this.MaxW
        }

        lx := X1 - o.left
        ly := Y1 - o.top
        if (lx < 0 || ly < 0 || lx + w > o.w || ly + 1 > o.h) {
            this.LastError := "полоса вне выхода"
            return 0
        }

        Critical On
        try {
            d := this._EnsureDup(this.OutputIndex)
            if (!d)
                return -1

            st := this._Grab(d, lx, ly, w, 1, toMs)
            if (st < 0)
                return -1
            if (st = 0) {
                this.LastGrabStatus := 0
                return 0
            }

            if (!this._MapPixels())
                return -1
            id := this._ScanShieldOnce(w, 1, minHits, stepN)
            this._UnmapPixels()

            this.LastResult := id
            return id
        } finally {
            this._UnmapPixels()
            Critical Off
        }
    }

    ; [FIX-04] timeoutMs приходит 8-м параметром; -1 = взять из объекта
    FindPixel(x1, y1, x2, y2, color, variation := "", step := "", timeoutMs := -1) {
        Critical On
        try {
            this.LastResult := 0
            this.LastError  := ""
            if (!this.ok || !this.pStagingTex)
                return -1

            toMs := (timeoutMs >= 0) ? timeoutMs : this.TimeoutMs

            if (variation = "")
                variation := this.DefaultVariation
            if (step = "")
                step := this.DefaultStep
            if (step < 1)
                step := 1
            if (variation < 0)
                variation := 0

            if (x2 < x1) {
                t := x1, x1 := x2, x2 := t
            }
            if (y2 < y1) {
                t := y1, y1 := y2, y2 := t
            }

            groups := this._OutputsFor(x1, y1, x2, y2)
            if (!groups.Length()) {
                this.LastError := "область вне экрана"
                return 0
            }

            for _, g in groups {
                d := this._EnsureDup(g.o.idx)
                if (!d)
                    return -1

                y := g.y1
                while (y <= g.y2) {
                    h := Min(this.MaxH, g.y2 - y + 1)
                    x := g.x1
                    while (x <= g.x2) {
                        w := Min(this.MaxW, g.x2 - x + 1)

                        st := this._Grab(d, x, y, w, h, toMs)
                        if (st < 0)
                            return -1
                        if (st > 0 && this._MapPixels()) {
                            if (this._ScanBuffer(0, 0, x, y, w, h, color, variation, step)) {
                                this.LastX := g.o.left + this.LastX
                                this.LastY := g.o.top  + this.LastY
                                this.LastResult := 1
                                this._UnmapPixels()
                                return {x: this.LastX, y: this.LastY}
                            }
                            this._UnmapPixels()
                        }
                        x += w
                    }
                    y += h
                }
            }
            return 0
        } finally {
            this._UnmapPixels()
            Critical Off
        }
    }

    ; [FIX-14] «как AHK PixelSearch»: любые координаты (в т.ч. весь экран),
    ; результат {x,y} / 0 / -1. таймаут берётся из Configure({TimeoutMs:…}).
    PixelSearch(x1, y1, x2, y2, color, variation := "", step := "") {
        return this.FindPixel(x1, y1, x2, y2, color, variation, step)
    }

    ; [FIX-04 & FIX-11] ранний отказ `if (W > MaxW || H > MaxH) return 0` убран:
    ; FindPixel сам режет область на плитки MaxW x MaxH. Now Scan(0,0,5120,1440)
    ; = 598 плиток при MaxW=200/MaxH=64 и НЕ отказывает
    ; this.TimeoutMs не пишется (раньше был oldT/try/finally - перебой)
    Scan(X1, Y1, W, H, TargetRGB, Variation := 48, TimeoutMs := 1, Step := 1) {
        this.LastResult := 0
        if (!this.pStagingTex || X1 < 0 || Y1 < 0 || W <= 0 || H <= 0)
            return 0

        toMs := (TimeoutMs >= 0) ? TimeoutMs : this.TimeoutMs
        r := this.FindPixel(X1, Y1, X1 + W - 1, Y1 + H - 1, TargetRGB, Variation, Step, toMs)
        return (IsObject(r) ? 1 : 0)
    }

    ; [FIX-10] полоса по StripW: X1,Y1 — левый верхний угол, высота 1 px
    ScanStrip(X1, Y1, TargetRGB, Variation := 48, TimeoutMs := 1, Step := 1) {
        w := this.StripW
        toMs := (TimeoutMs >= 0) ? TimeoutMs : this.TimeoutMs
        r := this.FindPixel(X1, Y1, X1 + w - 1, Y1, TargetRGB, Variation, Step, toMs)
        return (IsObject(r) ? 1 : 0)
    }

    ; [FIX-04] без oldT/try/finally: таймаут идёт параметром вниз
    ; ВАРИАНТ (осознанно): Step по умолчанию 1, а не 2, как было раньше —
    ; единое поведение с ScanShieldStripFast и предупреждение FIX-05
    ; (при step > 1 можно проскочить щит 1–2 px). _main.ahk этот метод
    ; в активном коде не вызывает (только в закомментированном блоке)
    ScanShieldStrip(X1, Y1, TimeoutMs := 1, Step := 1) {
        toMs := (TimeoutMs >= 0) ? TimeoutMs : this.TimeoutMs
        return this.ScanShieldStripFast(X1, Y1, 1, Step, toMs)
    }

    ; [FIX-03] полный пересбор (см. ПРИЛОЖЕНИЕ A):
    ;   - TimeoutMs — параметром; 0 от _main превращается в min 4 мс
    ;     (AcquireNextFrame(0) почти всегда WAIT_TIMEOUT -> ложное "")
    ;   - зоны режутся границами выхода, а не отбрасываются (мультимонитор)
    ;   - зоны любой высоты укладываются в СТРАНИЦЫ staging по dstY
    ;   - FIX-13: зона шире MaxW режется по x на куски, а не обрезается
    ;   - ОДИН _Acquire на все страницы выхода (кадр держится d.pRes)
    ;   - LastX/LastY переводятся в ЭКРАННЫЕ координаты
    ScanZones(zones, TimeoutMs := 4, Step := 4) {
        Critical On
        try {
            this.LastError  := ""
            this.LastResult := 0
            if (!this.ok || !this.pStagingTex || !IsObject(zones))
                return ""

            ; [FIX-03] 0 от _main не должен уходить в AcquireNextFrame(0)
            toMs := (TimeoutMs > 0) ? TimeoutMs : Max(this.TimeoutMs, 4)
            stepN := (Step < 1) ? 1 : Step

            ; [FIX-03] ScanZones пишет зоны в staging напрямую (_CopyRegion),
            ; поэтому старый ключ кэша больше не описывает содержимое staging
            this.ClearCache()

            valid := []
            for _, z in zones {
                if (!IsObject(z))
                    continue
                if (!z.HasKey("x") || !z.HasKey("y") || !z.HasKey("w") || !z.HasKey("h") || !z.HasKey("color"))
                    continue
                if (z.w <= 0 || z.h <= 0)
                    continue
                valid.Push({name: z.HasKey("name") ? z.name : ""
                          , x: z.x, y: z.y, w: z.w, h: z.h
                          , color: z.color
                          , tol: z.HasKey("var") ? z.var : this.DefaultVariation})
            }
            if (!valid.Length()) {
                this.LastError := "нет корректных зон"
                return ""
            }

            for _, o in this.outputs {
                if (o.rotated)
                    continue

                parts := []
                for _, z in valid {
                    zx1 := Max(z.x, o.left), zy1 := Max(z.y, o.top)
                    zx2 := Min(z.x + z.w, o.right), zy2 := Min(z.y + z.h, o.bottom)
                    if (zx2 <= zx1 || zy2 <= zy1)
                        continue                    ; зона не пересекает этот выход
                    cw := zx2 - zx1
                    ch := zy2 - zy1
                    ; [FIX-13] по x НЕ обрезает: режем зону на куски по MaxW,
                    ; иначе правый край зоны (5120 px при MaxW=256) терялся
                    xOff := 0
                    while (xOff < cw) {
                        ww := Min(this.MaxW, cw - xOff)
                        yOff := 0
                        while (yOff < ch) {
                            hh := Min(this.MaxH, ch - yOff)
                            parts.Push({name: z.name
                                      , lx: zx1 - o.left + xOff
                                      , ly: (zy1 - o.top) + yOff
                                      , w: ww, h: hh
                                      , sx: zx1 + xOff, sy: zy1 + yOff
                                      , color: z.color, tol: z.tol})
                            yOff += hh
                        }
                        xOff += ww
                    }
                }
                if (!parts.Length())
                    continue

                d := this._EnsureDup(o.idx)
                if (!d)
                    continue

                ; [FIX-03] ОДИН кадр на все страницы этого выхода
                st := this._Acquire(d, toMs)
                if (st != 1) {
                    this._ReleaseFrame(d)
                    ; [FIX-03] как в _Grab: битый дубликатор не оставляем жить
                    if (st = -1)
                        this._HandleError(d, d.lastHR)
                    continue
                }

                try {
                    i := 1
                    while (i <= parts.Length()) {
                        ; укладка частей в страницу staging по вертикали
                        group := []
                        dstY := 0
                        while (i <= parts.Length()) {
                            p := parts[i]
                            if (dstY + p.h > this.MaxH)
                                break
                            p.dstY := dstY
                            group.Push(p)
                            dstY += p.h
                            i++
                        }
                        if (!group.Length())
                            break

                        allOk := 1
                        for _, gz in group {
                            ; [FIX-02] каждая часть - в свою строку страницы
                            if (!this._CopyRegion(d, gz.lx, gz.ly, gz.w, gz.h, 0, gz.dstY)) {
                                allOk := 0
                                break
                            }
                        }
                        if (!allOk)
                            continue                    ; LastError уже выставлен _CopyRegion

                        if (!this._MapPixels())
                            continue

                        hit := 0
                        hitName := ""
                        for _, gz in group {
                            ; [FIX-03] cursorCheck = 0: координаты плитки не экранные
                            if (this._ScanBuffer(0, gz.dstY, 0, 0, gz.w, gz.h
                                               , gz.color, gz.tol, stepN, 0)) {
                                hit := 1
                                hitName := gz.name
                                ; [FIX-03] локальные -> экранные
                                this.LastX := gz.sx + this.LastX
                                this.LastY := gz.sy + this.LastY
                                this.LastResult := 1
                                break
                            }
                        }
                        this._UnmapPixels()
                        if (hit) {
                            this._ReleaseFrame(d)
                            return hitName
                        }
                    }
                } finally {
                    this._ReleaseFrame(d)
                }
            }
            return ""
        } finally {
            this._UnmapPixels()
            Critical Off
        }
    }

    GetTargetStrip(hwnd, ByRef outX, ByRef outY, ByRef outW) {
        ; [FIX-07] REF_H/REF_W/REF_Y/REF_DX были static под мой 5120x1440
        ; теперь это поля объекта (this.RefH/...) - меняются через Configure
        if (!hwnd)
            hwnd := DllCall("GetForegroundWindow", "Ptr")
        if (!hwnd)
            return 0
        ; [FIX-09] не дёргаем DllCall с пустыми буферами, если _Init не прошёл
        if (!this.ok || !this.pRectBuf || !this.pPointBuf) {
            this.LastError := "GetTargetStrip: объект не инициализирован"
            return 0
        }

        DllCall("GetClientRect", "Ptr", hwnd, "Ptr", this.pRectBuf)
        cw := NumGet(this.pRectBuf, 8, "Int")
        ch := NumGet(this.pRectBuf, 12, "Int")
        if (cw <= 0 || ch <= 0) {
            this.LastError := "GetClientRect: пустая клиентская область"
            return 0
        }

        NumPut(0, this.pPointBuf, 0, "Int")
        NumPut(0, this.pPointBuf, 4, "Int")
        DllCall("ClientToScreen", "Ptr", hwnd, "Ptr", this.pPointBuf)
        sx := NumGet(this.pPointBuf, 0, "Int")
        sy := NumGet(this.pPointBuf, 4, "Int")

        cx := sx + (cw >> 1)
        cy := sy + (ch >> 1)

        ; автоопределение монитора: сменился — пересоздаёт дубликатор
        oi := this._OutputForPoint(cx, cy)
        if (oi >= 0 && oi != this.OutputIndex) {
            this.OutputIndex := oi
            this.ReleaseAllDups()
            this.EnsureReady()
        }

        ; [FIX-07] защита от RefH = 0 (деление на ноль) - вариация хуже падения
        refH := (this.RefH > 0) ? this.RefH : 1440
        scale := ch / refH
        w := Round(this.RefW * scale)
        if (w < 8)
            w := 8
        if (w > this.MaxW)
            this.SetMaxSize(w, this.MaxH)

        this.StripW := w
        this.RefreshHz := this._RefreshHz()
        if (this.RefreshHz > 0) {
            this.FrameMs := 1000 / this.RefreshHz
            this.AutoCacheMs := Round(this.FrameMs * 0.6, 2)
        } else {
            this.AutoCacheMs := 0
        }

        outW := w
        outY := sy + Round(this.RefY * scale)
        outX := cx + Round(this.RefDX * scale)
        return 1
    }

    _RefreshHz() {
        ; EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &dm) -> dmDisplayFrequency (184)
        DllCall("RtlZeroMemory", "Ptr", this.pDevModeBuf, "UPtr", 220)
        NumPut(220, this.pDevModeBuf, 68, "UShort")        ; dmSize
        if (!DllCall("EnumDisplaySettingsW", "Ptr", 0, "UInt", 0xFFFFFFFF, "Ptr", this.pDevModeBuf, "Int"))
            return 0
        return NumGet(this.pDevModeBuf, 184, "UInt")
    }

    _OutputForPoint(x, y) {
        for _, o in this.outputs {
            if (o.rotated)
                continue
            if (x >= o.left && x < o.right && y >= o.top && y < o.bottom)
                return o.idx
        }
        return -1
    }

    ; [FIX-06] st = -1 (ACCESS_LOST / DEVICE_REMOVED) раньше просто терялся,
    ; и дубликатор оставался битым до конца боя. теперь идёт в _HandleError
    FlushFrame() {
        this.ClearCache()
        for idx, d in this.dups {
            if (!d.pDupl)
                continue
            this._ReleaseFrame(d)
            st := this._Acquire(d, 0)
            if (st = 1)
                this._ReleaseFrame(d)
            else if (st = -1)
                this._HandleError(d, d.lastHR)
        }
    }

    ; [FIX-15] защита от гигантских значений: D3D11 staging имеет предел,
    ; 100000 x 100000 x 4 = 40 ГБ -> CreateTexture2D падал/вешал драйвер
    ; при сбое создания staging размеры откатываются на прежние
    ; staging пересоздаётся - объект остаётся рабочим
    ; критерий «0 + LastError» при этом сохраняется
    SetMaxSize(w, h) {
        this.LastError := ""                 ; успех не должен оставлять старую ошибку
        if (w <= 0 || h <= 0) {
            this.LastError := "SetMaxSize: неверные размеры"
            return 0
        }
        if (w * h * 4 > 256 * 1024 * 1024) {
            this.LastError := "SetMaxSize: " (w * h * 4) " байт > 256 МБ"
            return 0
        }
        if (w = this.MaxW && h = this.MaxH)
            return 1
        if (!this.pDevice) {
            this.LastError := "SetMaxSize: устройство не создано (_Init не прошёл)"
            return 0
        }

        oldW := this.MaxW
        oldH := this.MaxH
        this.MaxW := w
        this.MaxH := h
        this.ClearCache()
        if (this.pStagingTex) {
            ObjRelease(this.pStagingTex)
            this.pStagingTex := 0
        }
        if (this._CreateStaging())
            return 1

        ; откат: не оставляет объект без staging-текстуры
        this.MaxW := oldW
        this.MaxH := oldH
        failMsg := this.LastError
        if (this._CreateStaging())
            this.LastError := "SetMaxSize: не удалось " w "x" h " (" failMsg
                . "); откат на " oldW "x" oldH
        return 0
    }

    ; [FIX-12] удобный подбор staging: SetScanLimits(5120, 1440) ->
    ; один буфер 29.5 МБ вместо 598 маленьких плиток. проверяет лимит D3D11
    SetScanLimits(maxW, maxH) {
        this.LastError := ""
        if (maxW <= 0 || maxH <= 0) {
            this.LastError := "SetScanLimits: неверные размеры"
            return 0
        }
        if (maxW * maxH * 4 > 256 * 1024 * 1024) {
            this.LastError := "SetScanLimits: > 256 MB staging"
            return 0
        }
        return this.SetMaxSize(maxW, maxH)
    }

    SelfTest() {
        if (!this.ok) {
            this.LastError := this.LastError ? this.LastError : "объект не инициализирован"
            return 0
        }
        if (!this.outputs.Length()) {
            this.LastError := "выходы не найдены"
            return 0
        }
        d := this._EnsureDup(this.OutputIndex)
        if (!d) {
            this.LastError := "vtable не соответствует этой сборке Windows: " . this.LastError
            return 0
        }
        return 1
    }

    _Now() {
        DllCall("kernel32\QueryPerformanceCounter", "Ptr", this.pQpcBuf)
        return NumGet(this.pQpcBuf, 0, "Int64")
    }

    _Delay(ms) {
        if (ms <= 0)
            return
        NumPut(-Round(ms * 10000), this.pDelayBuf, 0, "Int64")
        DllCall("ntdll\NtDelayExecution", "UChar", 0, "Ptr", this.pDelayBuf)
    }

    _OutputByIndex(idx) {
        for _, o in this.outputs {
            if (o.idx = idx)
                return o
        }
        return 0
    }

    _OutputsFor(x1, y1, x2, y2) {
        res := []
        for _, o in this.outputs {
            if (o.rotated)
                continue
            lx1 := Max(x1, o.left)
            ly1 := Max(y1, o.top)
            lx2 := Min(x2, o.right - 1)
            ly2 := Min(y2, o.bottom - 1)
            if (lx2 < lx1 || ly2 < ly1)
                continue
            res.Push({o: o, x1: lx1 - o.left, y1: ly1 - o.top
                    , x2: lx2 - o.left, y2: ly2 - o.top})
        }
        return res
    }

    _Hex(n) {
        return Format("{:08X}", n & 0xFFFFFFFF)
    }

    __Delete() {
        this._UnmapPixels()                 ; [FIX-01] безопасно при неполной сборке
        this.ReleaseAllDups()
        if (this.pStagingTex) {
            ObjRelease(this.pStagingTex)
            this.pStagingTex := 0
        }
        if (this.pContext) {
            ObjRelease(this.pContext)
            this.pContext := 0
        }
        if (this.pDevice) {
            ObjRelease(this.pDevice)
            this.pDevice := 0
        }
    }
}


InitCore() {
    Process, Priority, , H
    global FnSendInput, FnGetForegroundWindow, FnQPC, FnQPF
    global FnNtDelay,   FnNtSetTimerResolution
    global pF9Down,     pF9Up,                 pCombo, pQpcA, pDelayInt
    global Frequency,   TimerBoosted

    hUser := DllCall("GetModuleHandleW", "WStr", "user32.dll", "Ptr")
    hKern := DllCall("GetModuleHandleW", "WStr", "kernel32.dll", "Ptr")
    hNt   := DllCall("GetModuleHandleW", "WStr", "ntdll.dll", "Ptr")

    FnSendInput            := DllCall("GetProcAddress", "Ptr", hUser, "AStr", "SendInput", "Ptr")
    FnGetForegroundWindow  := DllCall("GetProcAddress", "Ptr", hUser, "AStr", "GetForegroundWindow", "Ptr")
    FnQPC                  := DllCall("GetProcAddress", "Ptr", hKern, "AStr", "QueryPerformanceCounter", "Ptr")
    FnQPF                  := DllCall("GetProcAddress", "Ptr", hKern, "AStr", "QueryPerformanceFrequency", "Ptr")
    FnNtDelay              := DllCall("GetProcAddress", "Ptr", hNt, "AStr", "NtDelayExecution", "Ptr")
    FnNtSetTimerResolution := DllCall("GetProcAddress", "Ptr", hNt, "AStr", "NtSetTimerResolution", "Ptr")

    DllCall(FnQPF, "Int64*", Frequency)
    if (!Frequency)
        Frequency := 1

    pF9Down   := DllCall("GlobalAlloc", "UInt", 0x40, "UPtr", 40, "Ptr")
    pF9Up     := DllCall("GlobalAlloc", "UInt", 0x40, "UPtr", 40, "Ptr")
    pCombo    := DllCall("GlobalAlloc", "UInt", 0x40, "UPtr", 120, "Ptr")
    pQpcA     := DllCall("GlobalAlloc", "UInt", 0x40, "UPtr", 8, "Ptr")
    pDelayInt := DllCall("GlobalAlloc", "UInt", 0x40, "UPtr", 8, "Ptr")

    FillKey(pF9Down, 0x43, 0)               
    FillKey(pF9Up,   0x43, 1)            
    FillKey(pCombo,      0x43, 0)           
    FillKey(pCombo + 40, 0x06, 0)          
    FillKey(pCombo + 80, 0x06, 1)  

    curRes := 0
    if (FnNtSetTimerResolution)
        DllCall(FnNtSetTimerResolution, "UInt", 5000, "UChar", 1, "UInt*", curRes)
    TimerBoosted := true
}

FillKey(addr, scan, isUp) {
    NumPut(1, addr + 0, 0, "UInt")                          ; type = INPUT_KEYBOARD
    NumPut(0, addr + 0, 8, "UShort")                        ; wVk = 0 (только скан-код)
    NumPut(scan, addr + 0, 10, "UShort")                    ; wScan
    NumPut(isUp ? 0x000A : 0x0008, addr + 0, 12, "UInt")    ; SCANCODE | KEYUP
    NumPut(0, addr + 0, 16, "UInt")                         ; time (система сама)
    NumPut(0xFFC3D44F, addr + 0, 24, "UPtr")                ; dwExtraInfo = KEY_IGNORE
}

SendInputBuf(p, n) {
    global FnSendInput
    return DllCall(FnSendInput, "UInt", n, "Ptr", p, "Int", 40)
}

NowQPC() {
    global FnQPC, pQpcA
    DllCall(FnQPC, "Ptr", pQpcA)
    return NumGet(pQpcA, 0, "Int64")
}

QPC(ByRef t) {
    global FnQPC, pQpcA
    DllCall(FnQPC, "Ptr", pQpcA)
    t := NumGet(pQpcA, 0, "Int64")
}

MsSince(t0) {
    global Frequency
    return (NowQPC() - t0) * 1000 / Frequency
}

NtDelayUs(us) {
    global FnNtDelay, pDelayInt
    if (!FnNtDelay)
        return
    NumPut(-Round(us * 10), pDelayInt, 0, "Int64")
    DllCall(FnNtDelay, "UChar", 0, "Ptr", pDelayInt)
}

DXGI_DelayUs(us) {
    global FnQPC, pQpcA, Frequency
    if (us <= 0)
        return

    DllCall(FnQPC, "Ptr", pQpcA)
    tStart := NumGet(pQpcA, 0, "Int64")
    targetTicks := Round(us * Frequency / 1000000)

    ; eсли задержка > 2 мс, основную часть спиt через NtDelayExecution (передавая Int64* напрямую)
    if (us > 2000) {
        sleep100ns := -Round((us - 1500) * 10)
        DllCall("ntdll\NtDelayExecution", "Int", 0, "Int64*", sleep100ns)
    }

    ; tочная доводка до микросекунды по аппаратному QPC (гарантирует паузу даже если NtDelay вернулся раньше)
    Loop {
        DllCall(FnQPC, "Ptr", pQpcA)
        if ((NumGet(pQpcA, 0, "Int64") - tStart) >= targetTicks)
            break
    }
}

CleanupAll() {
    global FnSendInput, FnNtSetTimerResolution, pF9Up, TimerBoosted, DXGI
    if (FnSendInput && pF9Up)
        DllCall(FnSendInput, "UInt", 1, "Ptr", pF9Up, "Int", 40)
    if (TimerBoosted && FnNtSetTimerResolution) {
        curRes := 0
        DllCall(FnNtSetTimerResolution, "UInt", 5000, "UChar", 0, "UInt*", curRes)
        TimerBoosted := false
    }
    if (IsObject(DXGI))
        DXGI.ReleaseAllDups()
}
