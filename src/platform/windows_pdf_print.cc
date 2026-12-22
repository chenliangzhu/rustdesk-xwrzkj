#define NOMINMAX
#include <windows.h>
#include <winspool.h>
#include <wingdi.h>

#include <winrt/base.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.Data.Pdf.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.UI.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace {

void WriteErr(char* errBuf, uint32_t errCap, const char* msg) {
    if (!errBuf || errCap == 0) return;
    if (!msg) {
        errBuf[0] = '\0';
        return;
    }
    std::snprintf(errBuf, static_cast<size_t>(errCap), "%s", msg);
}

struct RenderedPageBgra {
    uint32_t width = 0;
    uint32_t height = 0;
    bool landscapePage = false;
    std::vector<uint8_t> pixels;
};

} // namespace

extern "C" int PrintPDFRawData(
    const wchar_t* printerName,
    const wchar_t* docName,
    const uint8_t* rawData,
    uint32_t dataSize,
    int32_t copies,
    int32_t isMono,
    int32_t duplexMode,   // 0=simplex, 1=long-edge, 2=short-edge
    int32_t orientMode,   // 0=auto, 1=portrait, 2=landscape
    int32_t pageStart,    // 1-based
    int32_t pageEnd,      // 1-based, <=0 means through last page
    int32_t fitToPage,    // 1=fit printable margins, 0=actual 100% scale
    char* errBuf,
    uint32_t errCap)
{
    WriteErr(errBuf, errCap, "");

    if (!printerName || printerName[0] == L'\0') {
        WriteErr(errBuf, errCap, "目标打印机名称为空");
        return 1;
    }
    if (!rawData || dataSize == 0) {
        WriteErr(errBuf, errCap, "PDF 打印数据为空");
        return 2;
    }

    HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool needCoUninit = (hrCom == S_OK || hrCom == S_FALSE);
    struct CoGuard {
        bool active;
        ~CoGuard() {
            if (active) CoUninitialize();
        }
    } coGuard{needCoUninit};

    try {
        using namespace winrt::Windows::Storage::Streams;
        using namespace winrt::Windows::Data::Pdf;
        using namespace winrt::Windows::Graphics::Imaging;

        // 1. Open printer & build driver-validated DEVMODEW
        HANDLE hPrinter = nullptr;
        if (!OpenPrinterW(const_cast<LPWSTR>(printerName), &hPrinter, nullptr) || !hPrinter) {
            WriteErr(errBuf, errCap, "目标打印机不可用或驱动未就绪");
            return 3;
        }

        std::vector<uint8_t> dmStorage;
        DEVMODEW* pDevMode = nullptr;
        LONG dmSize = DocumentPropertiesW(
            nullptr, hPrinter, const_cast<LPWSTR>(printerName), nullptr, nullptr, 0);
        if (dmSize > 0) {
            dmStorage.assign(
                static_cast<size_t>(std::max<LONG>(dmSize, static_cast<LONG>(sizeof(DEVMODEW)))),
                0);
            auto* dm = reinterpret_cast<DEVMODEW*>(dmStorage.data());
            if (DocumentPropertiesW(
                    nullptr,
                    hPrinter,
                    const_cast<LPWSTR>(printerName),
                    dm,
                    nullptr,
                    DM_OUT_BUFFER) == IDOK)
            {
                dm->dmFields |= DM_COPIES;
                dm->dmCopies = 1;

                dm->dmFields |= DM_COLOR;
                dm->dmColor = (isMono != 0) ? DMCOLOR_MONOCHROME : DMCOLOR_COLOR;

                dm->dmFields |= DM_DUPLEX;
                if (duplexMode == 1) {
                    dm->dmDuplex = DMDUP_VERTICAL;
                } else if (duplexMode == 2) {
                    dm->dmDuplex = DMDUP_HORIZONTAL;
                } else {
                    dm->dmDuplex = DMDUP_SIMPLEX;
                }

                if (orientMode == 1) {
                    dm->dmFields |= DM_ORIENTATION;
                    dm->dmOrientation = DMORIENT_PORTRAIT;
                } else if (orientMode == 2) {
                    dm->dmFields |= DM_ORIENTATION;
                    dm->dmOrientation = DMORIENT_LANDSCAPE;
                }

                DocumentPropertiesW(
                    nullptr,
                    hPrinter,
                    const_cast<LPWSTR>(printerName),
                    dm,
                    dm,
                    DM_IN_BUFFER | DM_OUT_BUFFER);
                pDevMode = dm;
            }
        }
        ClosePrinter(hPrinter);
        hPrinter = nullptr;

        // 2. Load PDF from memory via native WinRT Windows.Data.Pdf (zero child processes, zero temp files)
        InMemoryRandomAccessStream pdfStream;
        {
            DataWriter writer(pdfStream);
            writer.WriteBytes(winrt::array_view<const uint8_t>(rawData, rawData + dataSize));
            writer.StoreAsync().get();
            writer.FlushAsync().get();
            (void)writer.DetachStream();
        }
        pdfStream.Seek(0);

        auto pdfDoc = PdfDocument::LoadFromStreamAsync(pdfStream).get();
        const int32_t totalPages = static_cast<int32_t>(pdfDoc.PageCount());
        if (totalPages <= 0) {
            WriteErr(errBuf, errCap, "PDF 文档页数为 0");
            return 4;
        }

        int32_t pStart = std::max<int32_t>(1, pageStart);
        int32_t pEnd = (pageEnd > 0) ? std::min<int32_t>(totalPages, pageEnd) : totalPages;
        if (pStart > pEnd) {
            pStart = 1;
            pEnd = totalPages;
        }
        const int32_t safeCopies = std::clamp<int32_t>(copies, 1, 99);

        // Probe target printer resolution once to pick optimal rasterization width (~300-600 DPI)
        HDC probeDc = CreateDCW(L"WINSPOOL", printerName, nullptr, pDevMode);
        if (!probeDc) {
            WriteErr(errBuf, errCap, "无法创建目标打印机绘图上下文");
            return 5;
        }
        const int baseHorzRes = GetDeviceCaps(probeDc, HORZRES);
        const int baseVertRes = GetDeviceCaps(probeDc, VERTRES);
        DeleteDC(probeDc);

        const uint32_t targetRenderDim = static_cast<uint32_t>(
            std::clamp<int>(std::max(baseHorzRes, baseVertRes), 1800, 4960));

        // 3. Pre-render selected pages once in memory
        std::vector<RenderedPageBgra> renderedPages;
        renderedPages.reserve(static_cast<size_t>(pEnd - pStart + 1));

        winrt::Windows::UI::Color whiteBg{};
        whiteBg.A = 255;
        whiteBg.R = 255;
        whiteBg.G = 255;
        whiteBg.B = 255;

        for (int32_t p = pStart; p <= pEnd; ++p) {
            auto page = pdfDoc.GetPage(static_cast<uint32_t>(p - 1));
            const auto sz = page.Size();
            const bool pageIsLandscape = (sz.Width > sz.Height);

            PdfPageRenderOptions ro;
            ro.BackgroundColor(whiteBg);
            if (pageIsLandscape) {
                ro.DestinationWidth(targetRenderDim);
            } else {
                const double aspect = (sz.Height > 1.0f) ? (sz.Width / sz.Height) : (1.0 / 1.4142);
                const uint32_t calcW = static_cast<uint32_t>(
                    std::clamp<double>(std::round(targetRenderDim * aspect), 1200.0, 4960.0));
                ro.DestinationWidth(calcW);
            }

            InMemoryRandomAccessStream imgStream;
            page.RenderToStreamAsync(imgStream, ro).get();
            imgStream.Seek(0);

            auto decoder = BitmapDecoder::CreateAsync(imgStream).get();
            const uint32_t imgW = decoder.PixelWidth();
            const uint32_t imgH = decoder.PixelHeight();
            auto provider = decoder.GetPixelDataAsync(
                BitmapPixelFormat::Bgra8,
                BitmapAlphaMode::Premultiplied,
                BitmapTransform{},
                ExifOrientationMode::IgnoreExifOrientation,
                ColorManagementMode::DoNotColorManage).get();
            auto rawPixels = provider.DetachPixelData();

            RenderedPageBgra item;
            item.width = imgW;
            item.height = imgH;
            item.landscapePage = pageIsLandscape;
            item.pixels.assign(rawPixels.begin(), rawPixels.end());

            // Composite any remaining alpha over pure white & apply ITU-R BT.601 grayscale if monochrome
            const size_t pxCount = static_cast<size_t>(imgW) * static_cast<size_t>(imgH);
            if (item.pixels.size() >= pxCount * 4) {
                uint8_t* ptr = item.pixels.data();
                for (size_t i = 0; i < pxCount; ++i) {
                    const uint32_t b = ptr[i * 4 + 0];
                    const uint32_t g = ptr[i * 4 + 1];
                    const uint32_t r = ptr[i * 4 + 2];
                    const uint32_t a = ptr[i * 4 + 3];
                    const uint32_t invA = 255u - a;
                    uint32_t cb = std::min<uint32_t>(255u, b + invA);
                    uint32_t cg = std::min<uint32_t>(255u, g + invA);
                    uint32_t cr = std::min<uint32_t>(255u, r + invA);
                    if (isMono != 0) {
                        const uint8_t y = static_cast<uint8_t>((77u * cr + 150u * cg + 29u * cb) >> 8);
                        ptr[i * 4 + 0] = y;
                        ptr[i * 4 + 1] = y;
                        ptr[i * 4 + 2] = y;
                    } else {
                        ptr[i * 4 + 0] = static_cast<uint8_t>(cb);
                        ptr[i * 4 + 1] = static_cast<uint8_t>(cg);
                        ptr[i * 4 + 2] = static_cast<uint8_t>(cr);
                    }
                    ptr[i * 4 + 3] = 255u;
                }
            }

            renderedPages.push_back(std::move(item));
            page.Close();
        }

        // 4. Spool via standard Win32 GDI Print Job (separate job per copy if duplex + odd pages so copy 2 never lands on back of copy 1)
        const bool separateJobsPerCopy = (duplexMode != 0) && ((renderedPages.size() % 2) == 1) && (safeCopies > 1);
        const int32_t outerJobs = separateJobsPerCopy ? safeCopies : 1;
        const int32_t innerCopies = separateJobsPerCopy ? 1 : safeCopies;

        for (int32_t jobIdx = 0; jobIdx < outerJobs; ++jobIdx) {
            HDC hdc = CreateDCW(L"WINSPOOL", printerName, nullptr, pDevMode);
            if (!hdc) {
                WriteErr(errBuf, errCap, "创建打印机 GDI 任务句柄失败");
                return 6;
            }

            DOCINFOW di{};
            di.cbSize = sizeof(DOCINFOW);
            di.lpszDocName = (docName && docName[0] != L'\0') ? docName : L"星网云打印文档";

            const int jobId = StartDocW(hdc, &di);
            if (jobId <= 0) {
                DeleteDC(hdc);
                WriteErr(errBuf, errCap, "打印机队列拒绝启动新打印作业");
                return 7;
            }

            bool ok = true;
            for (int32_t c = 0; c < innerCopies && ok; ++c) {
                for (const auto& pg : renderedPages) {
                    if (orientMode == 0 && pDevMode != nullptr) {
                        const short wantOrient = pg.landscapePage ? DMORIENT_LANDSCAPE : DMORIENT_PORTRAIT;
                        if (pDevMode->dmOrientation != wantOrient) {
                            pDevMode->dmFields |= DM_ORIENTATION;
                            pDevMode->dmOrientation = wantOrient;
                            ResetDCW(hdc, pDevMode);
                        }
                    }

                    if (StartPage(hdc) <= 0) {
                        ok = false;
                        break;
                    }

                    const int dcW = GetDeviceCaps(hdc, HORZRES);
                    const int dcH = GetDeviceCaps(hdc, VERTRES);
                    if (dcW > 0 && dcH > 0 && pg.width > 0 && pg.height > 0) {
                        SetStretchBltMode(hdc, HALFTONE);
                        SetBrushOrgEx(hdc, 0, 0, nullptr);

                        double scale = std::min(
                            static_cast<double>(dcW) / static_cast<double>(pg.width),
                            static_cast<double>(dcH) / static_cast<double>(pg.height));
                        if (fitToPage == 0) {
                            // Preserve 100% scale if already smaller than printable area; shrink only if overflowing
                            const int dpiX = std::max(72, GetDeviceCaps(hdc, LOGPIXELSX));
                            const double naturalW = (static_cast<double>(pg.width) / 300.0) * static_cast<double>(dpiX);
                            const double naturalScale = naturalW / static_cast<double>(pg.width);
                            scale = std::min(scale, naturalScale);
                        }

                        const int dstW = std::max(1, static_cast<int>(std::round(pg.width * scale)));
                        const int dstH = std::max(1, static_cast<int>(std::round(pg.height * scale)));
                        const int dstX = (dcW - dstW) / 2;
                        const int dstY = (dcH - dstH) / 2;

                        BITMAPINFO bmi{};
                        bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
                        bmi.bmiHeader.biWidth = static_cast<LONG>(pg.width);
                        bmi.bmiHeader.biHeight = -static_cast<LONG>(pg.height); // top-down DIB
                        bmi.bmiHeader.biPlanes = 1;
                        bmi.bmiHeader.biBitCount = 32;
                        bmi.bmiHeader.biCompression = BI_RGB;

                        StretchDIBits(
                            hdc,
                            dstX,
                            dstY,
                            dstW,
                            dstH,
                            0,
                            0,
                            static_cast<int>(pg.width),
                            static_cast<int>(pg.height),
                            pg.pixels.data(),
                            &bmi,
                            DIB_RGB_COLORS,
                            SRCCOPY);
                    }

                    if (EndPage(hdc) <= 0) {
                        ok = false;
                        break;
                    }
                }
            }

            if (ok) {
                EndDoc(hdc);
            } else {
                AbortDoc(hdc);
                DeleteDC(hdc);
                WriteErr(errBuf, errCap, "发送打印页数据到打印机驱动失败");
                return 8;
            }
            DeleteDC(hdc);
        }

        return 0;
    } catch (const winrt::hresult_error& ex) {
        std::string msg = "原生 PDF 渲染引擎异常 (HRESULT 0x";
        char hex[16]{};
        std::snprintf(hex, sizeof(hex), "%08X", static_cast<uint32_t>(ex.code().value));
        msg += hex;
        msg += ")";
        WriteErr(errBuf, errCap, msg.c_str());
        return 10;
    } catch (const std::exception& ex) {
        WriteErr(errBuf, errCap, ex.what());
        return 11;
    } catch (...) {
        WriteErr(errBuf, errCap, "原生 PDF 打印引擎发生未知异常");
        return 12;
    }
}
