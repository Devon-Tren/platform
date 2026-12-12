import PlatformKit
import SwiftUI

/// The first screen: pair with the Mac by scanning the code Settings › Remote shows, or pasting its link.
struct PairingView: View {
    @Environment(RemoteModel.self) private var model
    @State private var scanning = false
    @State private var cameraProblem: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "macbook.and.iphone").font(.system(size: 34, weight: .light)).foregroundStyle(Tone.accent)
                    Text("Platform Remote").font(.system(size: 30, weight: .bold)).foregroundStyle(Tone.text)
                    Text("Follow and steer Platform on your Mac from this iPhone: watch tasks run, approve plans, merge, retry and chat.")
                        .font(.system(size: 16)).foregroundStyle(Tone.textSoft)
                }
                .padding(.top, 36)

                VStack(alignment: .leading, spacing: 12) {
                    Text("Pair with your Mac").sectionLabel()
                    step(1, "On your Mac, open Platform, then Settings › Remote, and turn it on.")
                    step(2, "Click Pair an iPhone… to show a code.")
                    step(3, "Scan it here. This iPhone needs to be on the same Wi-Fi.")
                }
                .card()

                if model.pairing {
                    HStack(spacing: 10) {
                        ProgressView().tint(Tone.accent)
                        Text("Pairing with your Mac…").font(.system(size: 15)).foregroundStyle(Tone.textSoft)
                    }
                    .card(tint: Tone.accent)
                } else {
                    VStack(spacing: 10) {
                        Button {
                            cameraProblem = nil
                            model.pairingError = nil
                            scanning = true
                        } label: {
                            Label("Scan Code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.primary)
                        PasteButton(payloadType: String.self) { strings in
                            Task { @MainActor in model.handle(text: strings.first ?? "") }
                        }
                        .buttonBorderShape(.roundedRectangle(radius: 10))
                        .tint(Tone.raised)
                        .labelStyle(.titleAndIcon)
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Tone.lavenderGray.opacity(0.45), lineWidth: 1)
                            .allowsHitTesting(false))
                        .frame(maxWidth: .infinity)
                        Text("No camera, as in the Simulator? Click Copy Link on the Mac, then Paste here.")
                            .font(.system(size: 12.5)).foregroundStyle(Tone.textFaint).multilineTextAlignment(.center)
                    }
                }

                if let problem = model.pairingError ?? cameraProblem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 14)).foregroundStyle(Tone.warn)
                        .card(tint: Tone.warn)
                }

                Text("Nothing goes through the internet. This iPhone talks to the Mac directly on your Wi-Fi, encrypted with keys "
                     + "only the two of them hold. Pushing, terminals and settings stay on the Mac.")
                    .font(.system(size: 12.5)).foregroundStyle(Tone.textFaint)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 30)
        }
        .background(Tone.base.ignoresSafeArea())
        .sheet(isPresented: $scanning) {
            ScanSheet(found: { code in
                scanning = false
                model.handle(text: code)
            }, unavailable: { problem in
                scanning = false
                cameraProblem = problem
            })
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)").font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(Tone.accent)
                .frame(width: 22, height: 22).background(Tone.accentWash, in: Circle())
            Text(text).font(.system(size: 15)).foregroundStyle(Tone.textSoft).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ScanSheet: View {
    let found: (String) -> Void
    let unavailable: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .bottom) {
            QRScanner(found: found, unavailable: unavailable).ignoresSafeArea()
            RoundedRectangle(cornerRadius: 22).strokeBorder(Tone.accent.opacity(0.9), lineWidth: 2)
                .frame(width: 250, height: 250)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 12) {
                Text("Point the camera at the code in Platform's Settings › Remote.")
                    .font(.system(size: 15)).foregroundStyle(Tone.text).multilineTextAlignment(.center)
                Button("Cancel") { dismiss() }.buttonStyle(.secondary)
            }
            .padding(18)
            .frame(maxWidth: .infinity)
            .background(Tone.base.opacity(0.88))
        }
        .background(Color.black)
    }
}
