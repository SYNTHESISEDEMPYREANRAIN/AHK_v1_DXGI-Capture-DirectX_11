; =============================================================================
;  dx11sc.ahk — захват экрана через DXGI Desktop Duplication + поиск цвета
;  Версия для проекта: Win 11 / AHK 1.1.37.2 x64 / монитор 5120x1440@165 -> 240+
;
;  отличие от предыдущей версии
;   - кэш кадра считается по QPC, а не по A_TickCount (у того шаг ~15.6 мс,
;     что бесполезно при 6 мс/кадр и тем более при 4 мс/кадр)
;   - LastGrabStatus: 1 = свежий кадр, 2 = кэш/WAIT_TIMEOUT, 0 = нет данных,
;     -1 = ошибка. Внешний код по нему решает, спать 0.5 мс или нет
;   - на WAIT_TIMEOUT кэш отдаётся ТОЛЬКО при this.frameValid = 1 (жёсткая
;     проверка), иначе 0 — иначе можно бесконечно сканировать мусор
;   - ScanShieldStripFast: оба цвета щита за один захват и один Map, step=1,
;     анти-блик minHits (по умолчанию 2 пикселя)
;   - Configure() и EnsureReady(): быстрая смена режима и безопасный старт
;     без ReleaseAllDups() в конце каждого выстрела
;   - дубликатор живёт между фазами боя (убивает FPS именно пересоздание)
;
;  (то, чем пользуется главный скрипт):
;    MakeDpiAware()
;    DXGI := new DXGICapture(OutputIndex, MaxW, MaxH)
;    DXGI.ok / DXGI.LastError / DXGI.LastGrabStatus / DXGI.LastPresentTime
;    DXGI.Configure({TimeoutMs, CacheMs, StripW, IgnoreCursor, OutputIndex})
;    DXGI.EnsureReady()                 ; старт/восстановление дубликатора
;    DXGI.GetTargetStrip(hwnd, x, y, w) ; привязка полосы к окну игры
;    DXGI.ScanShieldStripFast(x, y, minHits) -> 0/1/2/-1
;    DXGI.FindPixel(x1,y1,x2,y2,color,tol,step) -> 0|-1|{x,y}
;    DXGI.Scan / ScanZones / FlushFrame / ClearCache / SetMaxSize
;    DXGI.ReleaseAllDups()              ; только при выходе/смене монитора
; =============================================================================

MakeDpiAware() {
    try {
        if !DllCall("SetThreadDpiAwarenessContext", "Ptr", -4, "Ptr")
            DllCall("SetThreadDpiAwarenessContext", "Ptr", -3, "Ptr")
    }
}


class DXGICapture {

    __New(OutputIndex := 0, MaxW := 256, MaxH := 64) {
        this.TimeoutMs        := 4         ; мс ожидания кадра (боевой режим: 0)
        this.DefaultStep      := 1
        this.DefaultVariation := 48
        this.CacheMs          := 0         ; 0 = кэш выключен (боевой режим)
        this.IgnoreCursor     := 0
        this.StripW           := 176
        this.RefreshHz        := 60        ; заполняется GetTargetStrip
        this.FrameMs          := 16.67
        this.AutoCacheMs      := 0         ; ~60% времени кадра монитора

        ; два цвета : 1 = фиолетовый 0xB300FF, 2 = розовый 0xFF00D2
        this.ShieldColors := [{id: 1, rgb: 0xB300FF, tol: 24}, {id: 2, rgb: 0xFF00D2, tol: 16}]

        this.OutputIndex := OutputIndex
        this.MaxW        := MaxW
        this.MaxH        := MaxH
        this.ScreenW     := 0
        this.ScreenH     := 0
        this.LastResult  := 0
        this.LastX       := 0
        this.LastY       := 0
        this.LastError   := ""
        this.ok          := 0
        this.mapped      := 0
        this.frameValid  := 0              ; 1 = в staging лежат валидные данные
        this.CacheKey    := ""
        this.CacheTick   := 0              ; QPC-тик
        this.Protected   := 0
        this.PointerVisible := 0
        this.PointerX    := 0
        this.PointerY    := 0
        this.LastPresentTime := 0          ; LastPresentTime из DXGI_OUTDUPL_FRAME_INFO
        this.LastGrabStatus  := 0          ; 1 свежий / 2 кэш / 0 нет данных / -1 ошибка
        this.dups        := {}
        this.outputs     := []
        this.qpcFreq     := 1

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
        for idx, d in this.dups
            this._ReleaseDup(d)
        this.dups := {}
        this.pDupl := 0
        this.fnAcquire := 0
        this.fnRelease := 0
        this.frameAcquired := 0
        this.ClearCache()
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


    _CopyRegion(d, lx, ly, w, h, dstX) {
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
        if (dstX < 0 || (dstX + w) > this.MaxW || h > this.MaxH) {
            this.LastError := "плитка больше staging-текстуры"
            ObjRelease(pTex2D)
            return 0
        }

        pBox := this.pBox
        NumPut(lx, pBox + 0, 0, "UInt")
        NumPut(ly, pBox + 4, 0, "UInt")
        NumPut(lx + w, pBox + 12, 0, "UInt")
        NumPut(ly + h, pBox + 16, 0, "UInt")

        DllCall(this.fnCopy, "Ptr", this.pContext
            , "Ptr", this.pStagingTex, "UInt", 0, "UInt", dstX, "UInt", 0, "UInt", 0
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

    _UnmapPixels() {
        if (!this.mapped)
            return
        DllCall(this.fnUnmap, "Ptr", this.pContext, "Ptr", this.pStagingTex, "UInt", 0)
        this.mapped := 0
    }

    ;================ПОИСК================;
    _ScanBuffer(baseX, baseY, x0, y0, w, h, color, variation, step) {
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
                            if (!this.IgnoreCursor || !this._IsCursorAt(hx, hy)) {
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

    _ScanShieldOnce(w, h, minHits) {
        pData    := this.MapPtr
        rowPitch := this.MapPitch
        c1 := this._scBounds[1]
        c2 := this._scBounds[2]
        h1 := 0, h2 := 0

        Loop, %h% {
            ptr := pData + (A_Index - 1) * rowPitch
            Loop, %w% {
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
                ptr += 4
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

    _Grab(d, lx, ly, w, h) {
        ; 1 = свежие данные, 2 = кэш (валидный), 0 = нет данных, -1 = ошибка
        key := d.idx . "|" . lx . "|" . ly . "|" . w . "|" . h

        ; кэш по QPC: при CacheMs = 0 ветка не работает
        if (this.CacheMs > 0 && this.frameValid && this.CacheKey = key) {
            if ((this._Now() - this.CacheTick) <= (this.CacheMs * this.qpcFreq / 1000)) {
                this.LastGrabStatus := 2
                return 2
            }
        }

        st := this._GrabOnce(d, lx, ly, w, h, this.TimeoutMs)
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
        if (this.frameValid && this.TimeoutMs = 0) {
            this.LastGrabStatus := 0
            return 0
        }
        ; данных для этой области ещё нет — одна попытка с бОльшим таймаутом
        st := this._GrabOnce(d, lx, ly, w, h, Max(this.TimeoutMs, 16))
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

    ScanShieldStripFast(X1, Y1, minHits := 2) {
        this.LastResult := 0
        if (!this.ok || !this.pStagingTex)
            return -1
        if (X1 < 0 || Y1 < 0)
            return 0
        if (minHits < 1)
            minHits := 1

        o := this._OutputByIndex(this.OutputIndex)
        if (!o)
            return -1

        w := this.StripW
        if (w > this.MaxW)
            w := this.MaxW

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

            st := this._Grab(d, lx, ly, w, 1)
            if (st < 0)
                return -1
            if (st = 0) {
                this.LastGrabStatus := 0
                return 0
            }

            if (!this._MapPixels())
                return -1
            id := this._ScanShieldOnce(w, 1, minHits)
            this._UnmapPixels()

            this.LastResult := id
            return id
        } finally {
            this._UnmapPixels()
            Critical Off
        }
    }

    FindPixel(x1, y1, x2, y2, color, variation := "", step := "") {
        Critical On
        try {
            this.LastResult := 0
            this.LastError  := ""
            if (!this.ok || !this.pStagingTex)
                return -1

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

                        st := this._Grab(d, x, y, w, h)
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

    Scan(X1, Y1, W, H, TargetRGB, Variation := 48, TimeoutMs := 1, Step := 1) {
        this.LastResult := 0
        if (!this.pStagingTex || X1 < 0 || Y1 < 0 || W <= 0 || H <= 0)
            return 0
        if (W > this.MaxW || H > this.MaxH)
            return 0

        oldT := this.TimeoutMs
        if (TimeoutMs > 0)
            this.TimeoutMs := TimeoutMs

        r := this.FindPixel(X1, Y1, X1 + W - 1, Y1 + H - 1, TargetRGB, Variation, Step)
        this.TimeoutMs := oldT
        return (IsObject(r) ? 1 : 0)
    }

    ScanShieldStrip(X1, Y1, TimeoutMs := 1, Step := 2) {
        return this.ScanShieldStripFast(X1, Y1, 1)
    }

    ScanZones(zones, TimeoutMs := 4, Step := 4) {
        Critical On
        try {
            this.LastError := ""
            if (!this.ok || !this.pStagingTex || !IsObject(zones))
                return ""

            stepN := (Step < 1) ? 1 : Step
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

                group := []
                dstX := 0
                for _, z in valid {
                    if (z.x < o.left || z.y < o.top || z.x + z.w > o.right || z.y + z.h > o.bottom)
                        continue
                    if (z.h > this.MaxH || (dstX + z.w) > this.MaxW)
                        continue
                    group.Push({z: z, dstX: dstX})
                    dstX += z.w
                }
                if (!group.Length())
                    continue

                d := this._EnsureDup(o.idx)
                if (!d)
                    continue

                st := this._Acquire(d, this.TimeoutMs)
                if (st != 1) {
                    this._ReleaseFrame(d)
                    continue
                }
                allOk := 1
                for _, gz in group {
                    if (!this._CopyRegion(d, gz.z.x - o.left, gz.z.y - o.top, gz.z.w, gz.z.h, gz.dstX)) {
                        allOk := 0
                        break
                    }
                }
                this._ReleaseFrame(d)
                if (!allOk)
                    continue

                if (!this._MapPixels())
                    continue
                for _, gz in group {
                    if (this._ScanBuffer(gz.dstX, 0, 0, 0, gz.z.w, gz.z.h, gz.z.color, gz.z.tol, stepN)) {
                        this._UnmapPixels()
                        this.LastResult := 1
                        this.LastX := gz.z.x + this.LastX
                        this.LastY := gz.z.y + this.LastY
                        return gz.z.name
                    }
                }
                this._UnmapPixels()
            }
            return ""
        } finally {
            this._UnmapPixels()
            Critical Off
        }
    }

    GetTargetStrip(hwnd, ByRef outX, ByRef outY, ByRef outW) {
        static REF_H := 1440, REF_W := 176, REF_Y := 97, REF_DX := -87

        if (!hwnd)
            hwnd := DllCall("GetForegroundWindow", "Ptr")
        if (!hwnd)
            return 0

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

        scale := ch / REF_H
        w := Round(REF_W * scale)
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
        outY := sy + Round(REF_Y * scale)
        outX := cx + Round(REF_DX * scale)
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

    FlushFrame() {
        this.ClearCache()
        for idx, d in this.dups {
            if (!d.pDupl)
                continue
            this._ReleaseFrame(d)
            st := this._Acquire(d, 0)
            if (st = 1)
                this._ReleaseFrame(d)
        }
    }

    SetMaxSize(w, h) {
        if (w = this.MaxW && h = this.MaxH)
            return 1
        this.MaxW := w
        this.MaxH := h
        this.ClearCache()
        if (this.pStagingTex) {
            ObjRelease(this.pStagingTex)
            this.pStagingTex := 0
        }
        return this._CreateStaging()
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
        this._UnmapPixels()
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

    ; Если задержка > 2 мс, основную часть спим через NtDelayExecution (передавая Int64* напрямую)
    if (us > 2000) {
        sleep100ns := -Round((us - 1500) * 10)
        DllCall("ntdll\NtDelayExecution", "Int", 0, "Int64*", sleep100ns)
    }

    ; Точная доводка до микросекунды по аппаратному QPC (гарантирует паузу даже если NtDelay вернулся раньше)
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
