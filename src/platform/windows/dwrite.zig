// DirectWrite bindings: factory + font collection/family/font/fontface +
// glyph-run analysis, enough to look up a system font, shape one line (glyph
// indices + design advances), read metrics, and rasterize a glyph to a
// coverage mask, one per layer for a colour glyph. Vtable prefixes are typed
// only through the methods the text system calls; earlier slots are
// pointer-sized placeholders.

const std = @import("std");
const win32 = @import("win32.zig");
const com = @import("com.zig");

const HRESULT = win32.HRESULT;
const GUID = win32.GUID;
const BOOL = win32.BOOL;
const RECT = win32.RECT;

pub const DWRITE_FACTORY_TYPE_SHARED: u32 = 0;

pub const DWRITE_FONT_WEIGHT_NORMAL: u32 = 400;
pub const DWRITE_FONT_STRETCH_NORMAL: u32 = 5;
pub const DWRITE_FONT_STYLE_NORMAL: u32 = 0;

pub const DWRITE_RENDERING_MODE_NATURAL: u32 = 4;
pub const DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC: u32 = 5;
pub const DWRITE_MEASURING_MODE_NATURAL: u32 = 0;

pub const DWRITE_TEXTURE_CLEARTYPE_3x1: u32 = 1;

pub const IID_IDWriteFactory = com.guid(
    0xb859ee5a,
    0xd838,
    0x4b5b,
    0xa2,
    0xe8,
    0x1a,
    0xdc,
    0x7d,
    0x93,
    0xdb,
    0x48,
);

pub const DWRITE_FONT_METRICS = extern struct {
    designUnitsPerEm: u16,
    ascent: u16,
    descent: u16,
    lineGap: i16,
    capHeight: u16,
    xHeight: u16,
    underlinePosition: i16,
    underlineThickness: u16,
    strikethroughPosition: i16,
    strikethroughThickness: u16,
};

pub const DWRITE_GLYPH_METRICS = extern struct {
    leftSideBearing: i32,
    advanceWidth: u32,
    rightSideBearing: i32,
    topSideBearing: i32,
    advanceHeight: u32,
    bottomSideBearing: i32,
    verticalOriginY: i32,
};

pub const DWRITE_GLYPH_OFFSET = extern struct {
    advanceOffset: f32,
    ascenderOffset: f32,
};

pub const DWRITE_GLYPH_RUN = extern struct {
    fontFace: *IDWriteFontFace,
    fontEmSize: f32,
    glyphCount: u32,
    glyphIndices: [*]const u16,
    glyphAdvances: ?[*]const f32,
    glyphOffsets: ?[*]const DWRITE_GLYPH_OFFSET,
    isSideways: BOOL,
    bidiLevel: u32,
};

pub const DWRITE_NO_PALETTE_INDEX: u16 = 0xFFFF;

pub const DWRITE_COLOR_GLYPH_RUN = extern struct {
    glyphRun: DWRITE_GLYPH_RUN,
    glyphRunDescription: ?*const anyopaque,
    baselineOriginX: f32,
    baselineOriginY: f32,
    runColor: [4]f32,
    paletteIndex: u16,

    comptime {
        std.debug.assert(@offsetOf(DWRITE_COLOR_GLYPH_RUN, "runColor") == 64);
        std.debug.assert(@sizeOf(DWRITE_COLOR_GLYPH_RUN) == 88);
    }
};

pub const IDWriteFactory = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteFactory) callconv(.winapi) u32,
        GetSystemFontCollection: *const fn (
            *IDWriteFactory,
            *?*IDWriteFontCollection,
            BOOL,
        ) callconv(.winapi) HRESULT,
        CreateCustomFontCollection: *const anyopaque,
        RegisterFontCollectionLoader: *const anyopaque,
        UnregisterFontCollectionLoader: *const anyopaque,
        CreateFontFileReference: *const fn (
            *IDWriteFactory,
            [*:0]const u16,
            ?*const anyopaque,
            *?*anyopaque,
        ) callconv(.winapi) HRESULT,
        CreateCustomFontFileReference: *const anyopaque,
        CreateFontFace: *const anyopaque,
        CreateRenderingParams: *const anyopaque,
        CreateMonitorRenderingParams: *const anyopaque,
        CreateCustomRenderingParams: *const anyopaque,
        RegisterFontFileLoader: *const anyopaque,
        UnregisterFontFileLoader: *const anyopaque,
        CreateTextFormat: *const anyopaque,
        CreateTypography: *const anyopaque,
        GetGdiInterop: *const anyopaque,
        CreateTextLayout: *const anyopaque,
        CreateGdiCompatibleTextLayout: *const anyopaque,
        CreateEllipsisTrimmingSign: *const anyopaque,
        CreateTextAnalyzer: *const anyopaque,
        CreateNumberSubstitution: *const anyopaque,
        CreateGlyphRunAnalysis: *const fn (
            *IDWriteFactory,
            *const DWRITE_GLYPH_RUN,
            f32,
            ?*const anyopaque,
            u32,
            u32,
            f32,
            f32,
            *?*IDWriteGlyphRunAnalysis,
        ) callconv(.winapi) HRESULT,
    };

    pub fn get_system_font_collection(
        self: *IDWriteFactory,
        out: *?*IDWriteFontCollection,
        check_updates: BOOL,
    ) HRESULT {
        return self.vtable.GetSystemFontCollection(self, out, check_updates);
    }
    pub fn create_font_file_reference(
        self: *IDWriteFactory,
        path: [*:0]const u16,
        out: *?*anyopaque,
    ) HRESULT {
        return self.vtable.CreateFontFileReference(self, path, null, out);
    }
    pub fn create_glyph_run_analysis(
        self: *IDWriteFactory,
        run: *const DWRITE_GLYPH_RUN,
        pixels_per_dip: f32,
        rendering_mode: u32,
        measuring_mode: u32,
        baseline_x: f32,
        baseline_y: f32,
        out: *?*IDWriteGlyphRunAnalysis,
    ) HRESULT {
        return self.vtable.CreateGlyphRunAnalysis(
            self,
            run,
            pixels_per_dip,
            null,
            rendering_mode,
            measuring_mode,
            baseline_x,
            baseline_y,
            out,
        );
    }
    pub fn release(self: *IDWriteFactory) void {
        _ = self.vtable.Release(self);
    }
};

pub const IID_IDWriteFactory5 = com.guid(
    0x958db99a,
    0xbe2a,
    0x4f09,
    0xaf,
    0x7d,
    0x65,
    0x18,
    0x98,
    0x03,
    0xd1,
    0xd3,
);

// IDWriteFactory5 (Win10 1703+), typed only at the slots the app-font and
// colour-glyph paths call. Factory5 carries the whole factory..factory4 chain, so the factory3
// CreateFontCollectionFromFontSet slot lives in this same vtable. The
// CreateFontFaceReference and ComputeGlyphOrigins overload pairs each occupy
// two fixed slots, so the indices below are stable.
pub const IDWriteFactory5 = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        // IUnknown (slots 0..2).
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteFactory5) callconv(.winapi) u32,
        // IDWriteFactory (slots 3..23).
        GetSystemFontCollection: *const anyopaque,
        CreateCustomFontCollection: *const anyopaque,
        RegisterFontCollectionLoader: *const anyopaque,
        UnregisterFontCollectionLoader: *const anyopaque,
        CreateFontFileReference: *const anyopaque,
        CreateCustomFontFileReference: *const anyopaque,
        CreateFontFace: *const anyopaque,
        CreateRenderingParams: *const anyopaque,
        CreateMonitorRenderingParams: *const anyopaque,
        CreateCustomRenderingParams: *const anyopaque,
        RegisterFontFileLoader: *const anyopaque,
        UnregisterFontFileLoader: *const anyopaque,
        CreateTextFormat: *const anyopaque,
        CreateTypography: *const anyopaque,
        GetGdiInterop: *const anyopaque,
        CreateTextLayout: *const anyopaque,
        CreateGdiCompatibleTextLayout: *const anyopaque,
        CreateEllipsisTrimmingSign: *const anyopaque,
        CreateTextAnalyzer: *const anyopaque,
        CreateNumberSubstitution: *const anyopaque,
        CreateGlyphRunAnalysis: *const anyopaque,
        // IDWriteFactory1 (slots 24..25).
        GetEudcFontCollection: *const anyopaque,
        CreateCustomRenderingParams1: *const anyopaque,
        // IDWriteFactory2 (slots 26..30).
        GetSystemFontFallback: *const anyopaque,
        CreateFontFallbackBuilder: *const anyopaque,
        TranslateColorGlyphRun: *const fn (
            *IDWriteFactory5,
            f32,
            f32,
            *const DWRITE_GLYPH_RUN,
            ?*const anyopaque,
            u32,
            ?*const anyopaque,
            u32,
            *?*IDWriteColorGlyphRunEnumerator,
        ) callconv(.winapi) HRESULT,
        CreateCustomRenderingParams2: *const anyopaque,
        CreateGlyphRunAnalysis2: *const anyopaque,
        // IDWriteFactory3 (slots 31..39).
        CreateGlyphRunAnalysis3: *const anyopaque,
        CreateCustomRenderingParams3: *const anyopaque,
        CreateFontFaceReferenceFromFile: *const anyopaque,
        CreateFontFaceReference: *const anyopaque,
        GetSystemFontSet: *const anyopaque,
        CreateFontSetBuilder: *const anyopaque,
        CreateFontCollectionFromFontSet: *const fn (
            *IDWriteFactory5,
            *anyopaque,
            *?*IDWriteFontCollection,
        ) callconv(.winapi) HRESULT,
        GetSystemFontCollection3: *const anyopaque,
        GetFontDownloadQueue: *const anyopaque,
        // IDWriteFactory4 (slots 40..42).
        TranslateColorGlyphRun4: *const anyopaque,
        ComputeGlyphOriginsGdi: *const anyopaque,
        ComputeGlyphOrigins: *const anyopaque,
        // IDWriteFactory5 (slot 43).
        CreateFontSetBuilder1: *const fn (
            *IDWriteFactory5,
            *?*IDWriteFontSetBuilder1,
        ) callconv(.winapi) HRESULT,
    };

    comptime {
        std.debug.assert(@offsetOf(VTable, "TranslateColorGlyphRun") ==
            28 * @sizeOf(*const anyopaque));
        std.debug.assert(@offsetOf(VTable, "CreateFontCollectionFromFontSet") ==
            37 * @sizeOf(*const anyopaque));
        std.debug.assert(@offsetOf(VTable, "CreateFontSetBuilder1") ==
            43 * @sizeOf(*const anyopaque));
    }

    // The run as its COLR layers in the font's first palette; fails when it has none.
    pub fn translate_color_glyph_run(
        self: *IDWriteFactory5,
        run: *const DWRITE_GLYPH_RUN,
        out: *?*IDWriteColorGlyphRunEnumerator,
    ) HRESULT {
        const mode = DWRITE_MEASURING_MODE_NATURAL;
        return self.vtable.TranslateColorGlyphRun(self, 0, 0, run, null, mode, null, 0, out);
    }
    pub fn create_font_set_builder(self: *IDWriteFactory5, out: *?*IDWriteFontSetBuilder1) HRESULT {
        return self.vtable.CreateFontSetBuilder1(self, out);
    }
    pub fn create_font_collection_from_font_set(
        self: *IDWriteFactory5,
        font_set: *anyopaque,
        out: *?*IDWriteFontCollection,
    ) HRESULT {
        return self.vtable.CreateFontCollectionFromFontSet(self, font_set, out);
    }
};

// The AddFontFaceReference overload pair occupies slots 3..4; AddFontFile (the
// IDWriteFontSetBuilder1 extension) sits past AddFontSet and CreateFontSet.
pub const IDWriteFontSetBuilder1 = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteFontSetBuilder1) callconv(.winapi) u32,
        AddFontFaceReferenceWithProperties: *const anyopaque,
        AddFontFaceReference: *const anyopaque,
        AddFontSet: *const anyopaque,
        CreateFontSet: *const fn (
            *IDWriteFontSetBuilder1,
            *?*anyopaque,
        ) callconv(.winapi) HRESULT,
        AddFontFile: *const fn (
            *IDWriteFontSetBuilder1,
            *anyopaque,
        ) callconv(.winapi) HRESULT,
    };

    comptime {
        std.debug.assert(@offsetOf(VTable, "AddFontFile") == 7 * @sizeOf(*const anyopaque));
    }

    pub fn add_font_file(self: *IDWriteFontSetBuilder1, file: *anyopaque) HRESULT {
        return self.vtable.AddFontFile(self, file);
    }
    pub fn create_font_set(self: *IDWriteFontSetBuilder1, out: *?*anyopaque) HRESULT {
        return self.vtable.CreateFontSet(self, out);
    }
    pub fn release(self: *IDWriteFontSetBuilder1) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFontCollection = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteFontCollection) callconv(.winapi) u32,
        GetFontFamilyCount: *const anyopaque,
        GetFontFamily: *const fn (
            *IDWriteFontCollection,
            u32,
            *?*IDWriteFontFamily,
        ) callconv(.winapi) HRESULT,
        FindFamilyName: *const fn (
            *IDWriteFontCollection,
            [*:0]const u16,
            *u32,
            *BOOL,
        ) callconv(.winapi) HRESULT,
    };

    pub fn find_family_name(
        self: *IDWriteFontCollection,
        name: [*:0]const u16,
        index: *u32,
        exists: *BOOL,
    ) HRESULT {
        return self.vtable.FindFamilyName(self, name, index, exists);
    }
    pub fn get_font_family(
        self: *IDWriteFontCollection,
        index: u32,
        out: *?*IDWriteFontFamily,
    ) HRESULT {
        return self.vtable.GetFontFamily(self, index, out);
    }
    pub fn release(self: *IDWriteFontCollection) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFontFamily = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteFontFamily) callconv(.winapi) u32,
        GetFontCollection: *const anyopaque,
        GetFontCount: *const anyopaque,
        GetFont: *const anyopaque,
        GetFamilyNames: *const anyopaque,
        GetFirstMatchingFont: *const fn (
            *IDWriteFontFamily,
            u32,
            u32,
            u32,
            *?*IDWriteFont,
        ) callconv(.winapi) HRESULT,
    };

    pub fn get_first_matching_font(
        self: *IDWriteFontFamily,
        weight: u32,
        stretch: u32,
        style: u32,
        out: *?*IDWriteFont,
    ) HRESULT {
        return self.vtable.GetFirstMatchingFont(self, weight, stretch, style, out);
    }
    pub fn release(self: *IDWriteFontFamily) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFont = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteFont) callconv(.winapi) u32,
        GetFontFamily: *const anyopaque,
        GetWeight: *const anyopaque,
        GetStretch: *const anyopaque,
        GetStyle: *const anyopaque,
        IsSymbolFont: *const anyopaque,
        GetFaceNames: *const anyopaque,
        GetInformationalStrings: *const anyopaque,
        GetSimulations: *const anyopaque,
        GetMetrics: *const anyopaque,
        HasCharacter: *const anyopaque,
        CreateFontFace: *const fn (*IDWriteFont, *?*IDWriteFontFace) callconv(.winapi) HRESULT,
    };

    pub fn create_font_face(self: *IDWriteFont, out: *?*IDWriteFontFace) HRESULT {
        return self.vtable.CreateFontFace(self, out);
    }
    pub fn release(self: *IDWriteFont) void {
        _ = self.vtable.Release(self);
    }
};

pub const IDWriteFontFace = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteFontFace) callconv(.winapi) u32,
        GetType: *const anyopaque,
        GetFiles: *const anyopaque,
        GetIndex: *const anyopaque,
        GetSimulations: *const anyopaque,
        IsSymbolFont: *const anyopaque,
        GetMetrics: *const fn (*IDWriteFontFace, *DWRITE_FONT_METRICS) callconv(.winapi) void,
        GetGlyphCount: *const anyopaque,
        GetDesignGlyphMetrics: *const fn (
            *IDWriteFontFace,
            [*]const u16,
            u32,
            [*]DWRITE_GLYPH_METRICS,
            BOOL,
        ) callconv(.winapi) HRESULT,
        GetGlyphIndices: *const fn (
            *IDWriteFontFace,
            [*]const u32,
            u32,
            [*]u16,
        ) callconv(.winapi) HRESULT,
    };

    pub fn get_metrics(self: *IDWriteFontFace, out: *DWRITE_FONT_METRICS) void {
        self.vtable.GetMetrics(self, out);
    }
    pub fn get_design_glyph_metrics(
        self: *IDWriteFontFace,
        ids: [*]const u16,
        count: u32,
        out: [*]DWRITE_GLYPH_METRICS,
    ) HRESULT {
        return self.vtable.GetDesignGlyphMetrics(self, ids, count, out, win32.FALSE);
    }
    pub fn get_glyph_indices(
        self: *IDWriteFontFace,
        codepoints: [*]const u32,
        count: u32,
        out: [*]u16,
    ) HRESULT {
        return self.vtable.GetGlyphIndices(self, codepoints, count, out);
    }
    pub fn release(self: *IDWriteFontFace) void {
        _ = self.vtable.Release(self);
    }
};

pub const IID_IDWriteFontFace2 = com.guid(
    0xd8b768ff,
    0x64bc,
    0x4e66,
    0x98,
    0x2b,
    0xec,
    0x8e,
    0x87,
    0xf6,
    0x93,
    0xf7,
);

pub const IDWriteFontFace2 = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        // IUnknown, IDWriteFontFace and IDWriteFontFace1 (slots 0..29).
        inherited: [30]*const anyopaque,
        IsColorFont: *const fn (*IDWriteFontFace2) callconv(.winapi) BOOL,
    };

    pub fn is_color_font(self: *IDWriteFontFace2) bool {
        return self.vtable.IsColorFont(self) != win32.FALSE;
    }
};

pub const IDWriteColorGlyphRunEnumerator = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const anyopaque,
        MoveNext: *const fn (*IDWriteColorGlyphRunEnumerator, *BOOL) callconv(.winapi) HRESULT,
        GetCurrentRun: *const fn (
            *IDWriteColorGlyphRunEnumerator,
            *?*const DWRITE_COLOR_GLYPH_RUN,
        ) callconv(.winapi) HRESULT,
    };

    pub fn move_next(self: *IDWriteColorGlyphRunEnumerator, has_run: *BOOL) HRESULT {
        return self.vtable.MoveNext(self, has_run);
    }
    // The run belongs to the enumerator and lasts until the next move.
    pub fn get_current_run(
        self: *IDWriteColorGlyphRunEnumerator,
        out: *?*const DWRITE_COLOR_GLYPH_RUN,
    ) HRESULT {
        return self.vtable.GetCurrentRun(self, out);
    }
};

pub const IDWriteGlyphRunAnalysis = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IDWriteGlyphRunAnalysis) callconv(.winapi) u32,
        GetAlphaTextureBounds: *const fn (
            *IDWriteGlyphRunAnalysis,
            u32,
            *RECT,
        ) callconv(.winapi) HRESULT,
        CreateAlphaTexture: *const fn (
            *IDWriteGlyphRunAnalysis,
            u32,
            *const RECT,
            [*]u8,
            u32,
        ) callconv(.winapi) HRESULT,
    };

    pub fn get_alpha_texture_bounds(
        self: *IDWriteGlyphRunAnalysis,
        texture_type: u32,
        out: *RECT,
    ) HRESULT {
        return self.vtable.GetAlphaTextureBounds(self, texture_type, out);
    }
    pub fn create_alpha_texture(
        self: *IDWriteGlyphRunAnalysis,
        texture_type: u32,
        bounds: *const RECT,
        buf: [*]u8,
        size: u32,
    ) HRESULT {
        return self.vtable.CreateAlphaTexture(self, texture_type, bounds, buf, size);
    }
    pub fn release(self: *IDWriteGlyphRunAnalysis) void {
        _ = self.vtable.Release(self);
    }
};

pub extern "dwrite" fn DWriteCreateFactory(
    factory_type: u32,
    iid: *const GUID,
    factory: *?*anyopaque,
) callconv(.winapi) HRESULT;
