import AppKit
import StreamDeckCore
import SwiftUI

struct EpdImageManagerView: View {
    @ObservedObject var viewModel: StreamDeckViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showHitboxOverlay = false

    private var isBusy: Bool {
        viewModel.isUploadingBitmap || viewModel.isProcessingImage
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("800 × 480 Monochrome E-Paper UI (SSD1677)")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(SeeedTheme.textPrimary)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.isConnected ? SeeedTheme.seeedGreen : SeeedTheme.textMuted)
                            .frame(width: 8, height: 8)
                        Text(
                            viewModel.isConnected
                                ? "Connected to reTerminal Sticky (\(viewModel.connectedPortShortName ?? "")) — Ready for Live Sync"
                                : "Device Disconnected — You can still dither and export StreamDeck_Bitmap.h or PNG"
                        )
                        .font(.system(size: 11))
                        .foregroundColor(viewModel.isConnected ? SeeedTheme.seeedGreen : SeeedTheme.textSecondary)
                    }
                }

                Spacer()

                Toggle("Show 15 Hitboxes", isOn: $showHitboxOverlay)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .foregroundColor(SeeedTheme.textSecondary)

                Button {
                    viewModel.chooseCustomEpdImage()
                } label: {
                    Label("Choose 800×480 Image...", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(SeeedButtonStyle(variant: .primary))
                .disabled(viewModel.isUploadingBitmap)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(SeeedTheme.bgHeader)

            Divider().overlay(SeeedTheme.borderSubtle)

            // 800x480 Preview Canvas
            ZStack {
                SeeedTheme.bgWindow

                ZStack {
                    if let cgImage = viewModel.masterBitmap {
                        let nsImage = NSImage(
                            cgImage: cgImage,
                            size: NSSize(width: cgImage.width, height: cgImage.height)
                        )
                        Image(nsImage: nsImage)
                            .resizable()
                            .interpolation(.none)
                            .frame(width: 800, height: 480)
                    } else {
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 800, height: 480)
                            .overlay(
                                VStack(spacing: 8) {
                                    Image(systemName: "photo")
                                        .font(.system(size: 36))
                                        .foregroundColor(.gray)
                                    Text("No 800×480 E-Paper image loaded")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundColor(.gray)
                                }
                            )
                    }

                    if showHitboxOverlay {
                        ZStack(alignment: .topLeading) {
                            ForEach(0..<EpdBitmapEngine.buttonRects.count, id: \.self) { idx in
                                let rect = EpdBitmapEngine.buttonRects[idx]
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(SeeedTheme.seeedGreen, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                                    .background(SeeedTheme.seeedGreen.opacity(0.08))
                                    .frame(width: rect.width, height: rect.height)
                                    .overlay(
                                        Text(String(format: "#%02d", idx + 1))
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundColor(SeeedTheme.deepInk)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(SeeedTheme.seeedGreen)
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                            .padding(5),
                                        alignment: .topLeading
                                    )
                                    .offset(x: rect.minX, y: rect.minY)
                            }
                        }
                        .frame(width: 800, height: 480, alignment: .topLeading)
                        .allowsHitTesting(false)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(SeeedTheme.borderCard, lineWidth: 1)
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16)
            .background(SeeedTheme.bgWindow)

            Divider().overlay(SeeedTheme.borderSubtle)

            // Bottom Action Bar
            VStack(alignment: .leading, spacing: 10) {
                if viewModel.isUploadingBitmap {
                    ProgressView(value: viewModel.uploadProgress, total: 1.0)
                        .tint(SeeedTheme.seeedGreen)
                } else if viewModel.isProcessingImage {
                    ProgressView()
                        .controlSize(.small)
                }

                if !viewModel.imageStatusMessage.isEmpty {
                    Text(viewModel.imageStatusMessage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(viewModel.imageStatusIsError ? SeeedTheme.accentRose : SeeedTheme.seeedGreen)
                }

                HStack(spacing: 10) {
                    Button {
                        viewModel.uploadCurrentBitmapToDevice()
                    } label: {
                        Label("Upload to reTerminal", systemImage: "bolt.fill")
                    }
                    .buttonStyle(SeeedButtonStyle(variant: .primary))
                    .disabled(!viewModel.isConnected || isBusy || viewModel.masterBitmap == nil)

                    Button {
                        viewModel.saveBitmapHeaderWithPanel()
                    } label: {
                        Label("Save StreamDeck_Bitmap.h", systemImage: "doc.text.fill")
                    }
                    .buttonStyle(SeeedButtonStyle(variant: .secondary))
                    .disabled(isBusy || viewModel.masterBitmap == nil)

                    Button {
                        viewModel.exportPNGWithPanel()
                    } label: {
                        Label("Export PNG", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(SeeedButtonStyle(variant: .ghost))
                    .disabled(isBusy || viewModel.masterBitmap == nil)

                    Button {
                        viewModel.resetBitmapToDefault()
                    } label: {
                        Label("Reset Default", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(SeeedButtonStyle(variant: .ghost))
                    .disabled(viewModel.isUploadingBitmap)

                    Spacer()

                    Button("Done") {
                        dismiss()
                    }
                    .buttonStyle(SeeedButtonStyle(variant: .ghost))
                    .disabled(viewModel.isUploadingBitmap)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(SeeedTheme.bgHeader)
        }
        .frame(width: 860, height: 650)
        .background(SeeedTheme.bgWindow)
    }
}
