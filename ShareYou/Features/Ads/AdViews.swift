import SwiftUI
import GoogleMobileAds

/// Adaptive anchored banner. Hidden for Premium users and when ads cannot be requested.
struct AdBanner: View {
    @EnvironmentObject private var ads: AdsManager
    @EnvironmentObject private var store: StoreService
    @EnvironmentObject private var router: Router
    @State private var loaded = false
    @State private var bannerHeight: CGFloat = 50
    @State private var loadKey = 0

    var body: some View {
        if !ads.adsOff && ads.sdkReady && AdConfig.usable(AdConfig.banner) {
            VStack(spacing: 4) {
                GeometryReader { geo in
                    BannerRepresentable(width: geo.size.width, loaded: $loaded, height: $bannerHeight)
                        .id(loadKey)
                }
                .frame(height: bannerHeight)
                .opacity(loaded ? 1 : 0.01) // keep layout so the request can complete
                if loaded {
                    #if DEBUG || USE_TEST_ADS
                    Text("Test ads").font(.caption2).foregroundStyle(.secondary)
                    #endif
                    Button("Remove ads") { router.paywall() }.font(.caption2)
                }
            }
            .onChange(of: ads.sdkReady) { ready in
                if ready {
                    loaded = false
                    bannerHeight = 50
                    loadKey += 1
                }
            }
        }
    }
}

private struct BannerRepresentable: UIViewRepresentable {
    let width: CGFloat
    @Binding var loaded: Bool
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(loaded: $loaded, height: $height) }

    func makeUIView(context: Context) -> BannerView {
        // GMA 13+: largeAnchoredAdaptiveBanner (Google's current API).
        let w = max(width, UIScreen.main.bounds.width, 320)
        let banner = BannerView(adSize: largeAnchoredAdaptiveBanner(width: w))
        banner.adUnitID = AdConfig.banner
        banner.rootViewController = UIHelpers.topViewController()
        banner.delegate = context.coordinator
        banner.paidEventHandler = { value in
            AdsManager.trackPaidImpression(value, unitID: AdConfig.banner, format: "banner")
        }
        // Load immediately — root VC can be attached later (matches Google SwiftUI sample).
        Log.d("Banner requesting unit=\(AdConfig.banner)")
        context.coordinator.startedLoad = true
        banner.load(Request())
        return banner
    }

    func updateUIView(_ banner: BannerView, context: Context) {
        if banner.rootViewController == nil {
            banner.rootViewController = UIHelpers.topViewController()
        }
    }

    @MainActor final class Coordinator: NSObject, BannerViewDelegate {
        @Binding var loaded: Bool
        @Binding var height: CGFloat
        var startedLoad = false
        private var retryCount = 0
        init(loaded: Binding<Bool>, height: Binding<CGFloat>) {
            _loaded = loaded
            _height = height
        }
        func bannerViewDidReceiveAd(_ bannerView: BannerView) {
            loaded = true
            let h = bannerView.adSize.size.height
            height = h > 0 ? h : 90
            Log.d("Banner loaded height=\(Int(height))")
        }
        func bannerView(_ bannerView: BannerView, didFailToReceiveAdWithError error: Error) {
            loaded = false
            Log.d("Banner failed unit=\(bannerView.adUnitID ?? "?"): \(error.localizedDescription)")
            // First failure: switch to Banner 2 when it differs from Banner 1.
            if retryCount == 0,
               AdConfig.usable(AdConfig.banner2),
               AdConfig.banner2 != bannerView.adUnitID {
                retryCount += 1
                bannerView.adUnitID = AdConfig.banner2
                Log.d("Banner fallback to unit=\(AdConfig.banner2)")
                bannerView.load(Request())
                return
            }
            guard retryCount < 2 else { return }
            retryCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak bannerView] in
                guard let bannerView else { return }
                if bannerView.rootViewController == nil {
                    bannerView.rootViewController = UIHelpers.topViewController()
                }
                Log.d("Banner retry #\(self.retryCount)")
                bannerView.load(Request())
            }
        }
    }
}

/// Native ad card for Home (Android's NativeAdCard), built in code — no XIB.
struct NativeAdCard: View {
    @EnvironmentObject private var ads: AdsManager
    @StateObject private var loader = NativeAdLoader()

    var body: some View {
        if !ads.adsOff, AdConfig.usable(AdConfig.native) {
            Group {
                if let ad = loader.ad {
                    NativeAdRepresentable(ad: ad)
                        .frame(height: 300)
                        .background(Brand.card, in: RoundedRectangle(cornerRadius: 20))
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                }
            }
            .onAppear { loader.load() }
            .onChange(of: ads.sdkReady) { ready in if ready { loader.reload() } }
            .onChange(of: ads.canRequestAds) { ok in if ok { loader.reload() } }
        }
    }
}

@MainActor
final class NativeAdLoader: NSObject, ObservableObject, NativeAdLoaderDelegate {
    @Published var ad: NativeAd?
    private var adLoader: AdLoader?
    private var loading = false
    private var retries = 0

    func load() {
        guard AdsManager.shared.sdkReady, !AdsManager.shared.adsOff else { return }
        guard ad == nil, !loading else { return }
        loading = true
        let loader = AdLoader(
            adUnitID: AdConfig.native,
            rootViewController: UIHelpers.topViewController(),
            adTypes: [.native],
            options: nil
        )
        loader.delegate = self
        adLoader = loader
        Log.d("Native requesting unit=\(AdConfig.native.prefix(28))…")
        loader.load(Request())
    }

    func reload() {
        ad = nil
        adLoader = nil
        loading = false
        retries = 0
        load()
    }

    nonisolated func adLoader(_ adLoader: AdLoader, didReceive nativeAd: NativeAd) {
        Task { @MainActor in
            self.loading = false
            self.retries = 0
            nativeAd.paidEventHandler = { value in
                AdsManager.trackPaidImpression(value, unitID: AdConfig.native, format: "native")
            }
            self.ad = nativeAd
            Log.d("Native loaded")
        }
    }

    nonisolated func adLoader(_ adLoader: AdLoader, didFailToReceiveAdWithError error: Error) {
        Task { @MainActor in
            self.loading = false
            self.adLoader = nil
            Log.d("Native failed: \(error.localizedDescription)")
            guard self.retries < 3 else { return }
            self.retries += 1
            let delay = UInt64(self.retries) * 2_000_000_000
            try? await Task.sleep(nanoseconds: delay)
            self.load()
        }
    }
}

private struct NativeAdRepresentable: UIViewRepresentable {
    let ad: NativeAd

    func makeUIView(context: Context) -> NativeAdView {
        let view = NativeAdView()

        let badge = UILabel()
        badge.text = "Ad"
        badge.font = .preferredFont(forTextStyle: .caption2)
        badge.textColor = .white
        badge.backgroundColor = UIColor(red: 0.96, green: 0.62, blue: 0.04, alpha: 1)
        badge.layer.cornerRadius = 4
        badge.clipsToBounds = true
        badge.textAlignment = .center

        let choices = AdChoicesView()
        choices.isUserInteractionEnabled = true

        let icon = UIImageView()
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 8
        icon.clipsToBounds = true

        let headline = UILabel()
        headline.font = .preferredFont(forTextStyle: .headline)
        headline.adjustsFontForContentSizeCategory = true
        headline.numberOfLines = 2

        let body = UILabel()
        body.font = .preferredFont(forTextStyle: .footnote)
        body.adjustsFontForContentSizeCategory = true
        body.textColor = .secondaryLabel
        body.numberOfLines = 2

        let media = MediaView()
        media.contentMode = .scaleAspectFill
        media.clipsToBounds = true

        let cta = UIButton(type: .system)
        cta.isUserInteractionEnabled = false // the SDK handles the click
        cta.backgroundColor = UIColor(red: 0, green: 0.776, blue: 0.973, alpha: 1)
        cta.setTitleColor(UIColor(red: 0, green: 0.169, blue: 0.227, alpha: 1), for: .normal)
        cta.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        cta.layer.cornerRadius = 10

        [badge, choices, icon, headline, body, media, cta].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview($0)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            icon.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            icon.widthAnchor.constraint(equalToConstant: 40),
            icon.heightAnchor.constraint(equalToConstant: 40),
            headline.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            headline.trailingAnchor.constraint(equalTo: badge.leadingAnchor, constant: -8),
            headline.topAnchor.constraint(equalTo: icon.topAnchor),
            badge.trailingAnchor.constraint(equalTo: choices.leadingAnchor, constant: -6),
            badge.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            badge.widthAnchor.constraint(equalToConstant: 26),
            choices.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            choices.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            choices.widthAnchor.constraint(equalToConstant: 20),
            choices.heightAnchor.constraint(equalToConstant: 20),
            body.leadingAnchor.constraint(equalTo: headline.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            body.topAnchor.constraint(equalTo: headline.bottomAnchor, constant: 2),
            media.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            media.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            media.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 8),
            media.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
            media.bottomAnchor.constraint(equalTo: cta.topAnchor, constant: -8),
            cta.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            cta.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            cta.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            cta.heightAnchor.constraint(equalToConstant: 44)
        ])

        view.iconView = icon
        view.headlineView = headline
        view.bodyView = body
        view.mediaView = media
        view.callToActionView = cta
        view.adChoicesView = choices
        return view
    }

    func updateUIView(_ view: NativeAdView, context: Context) {
        (view.headlineView as? UILabel)?.text = ad.headline
        (view.bodyView as? UILabel)?.text = ad.body
        (view.iconView as? UIImageView)?.image = ad.icon?.image
        view.iconView?.isHidden = ad.icon == nil
        (view.callToActionView as? UIButton)?.setTitle(ad.callToAction, for: .normal)
        view.callToActionView?.isHidden = ad.callToAction == nil
        view.mediaView?.mediaContent = ad.mediaContent
        // Assign last so the SDK wires click/impression tracking to registered views.
        view.nativeAd = ad
    }
}
