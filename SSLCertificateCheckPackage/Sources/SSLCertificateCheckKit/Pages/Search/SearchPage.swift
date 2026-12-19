//
//  SearchPage.swift
//
//
//  Created by Yuya Oka on 2023/10/13.
//

import ComposableArchitecture
import Database
import DependenciesInterfaces
import Logger
import SFSafeSymbols
import StoreKit
import SwiftUI
import X509Parser

@Reducer
public struct SearchReducer: Sendable {
  // MARK: - Destination
  @Reducer
  public enum Destination {
    case searchResult(SearchResultReducer)
    case qrCodeScan(QRCodeScanFeature)
    case alert(AlertState<Alert>)

    // MARK: - Alert
    @CasePathable
    public enum Alert: Equatable {
      case watch(URL)
    }
  }

  // MARK: - State
  @ObservableState
  public struct State: Equatable {
    // MARK: - Properties
    public var searchButtonDisabled = true
    public var text: String = ""
    public var isShareExtensionImageShow = false
    public var searchPageBottomBannerAdUnitID: String?
    public var searchableURL: URL?
    public var isCheckFirstExperience = false
    public var isRequestReview = false
    public var isLoading = false
    @Presents public var destination: Destination.State?
    @Shared(.inMemory(.isPremiumSubscriptionIsActive))
    public var isPremiumActive = false
  }

  // MARK: - Action
  public enum Action {
    case onAppear
    case preloadRewardedAds
    case textChanged(String)
    case showQRCodeScan
    case pasteURLChanged(URL)
    case universalLinksURLChanged(URL)
    case showBeforeAdsAlertIfNeeded
    case search(URL)
    case toggleIntroductionShareExtension
    case checkFirstExperience
    case displayedRequestReview
    case searchResponse(Result<[X509], Error>)
    case checkFirstExperienceResponse(Result<Bool, Error>)
    case destination(PresentationAction<Destination.Action>)

    // MARK: - Error
    @CasePathable
    public enum Error: Swift::Error {
      case search
      case checkFirstExperience
    }
  }

  // MARK: - Properties
  @Dependency(\.adUnitID)
  private var adUnitID
  @Dependency(\.database)
  private var database
  @Dependency(\.date)
  private var date
  @Dependency(\.search)
  private var search
  @Dependency(\.keyValueStore)
  private var keyValueStore
  @Dependency(\.rewardedInterstitialAd)
  private var rewardedInterstitialAd
  @Dependency(\.uuid)
  private var uuid

  // MARK: - Body
  public var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .onAppear:
        guard !state.isPremiumActive else { return .none }
        state.searchPageBottomBannerAdUnitID = try? adUnitID.searchPageBottomBannerAdUnitID()
        return .send(.preloadRewardedAds)
      case .preloadRewardedAds:
        guard !state.isPremiumActive else { return .none }
        return .run(
          priority: .background,
          operation: { _ in
            try await rewardedInterstitialAd.load()
          },
        )
      case let .textChanged(text):
        state.text = text
        guard !state.text.isEmpty,
              let url = URL(string: "https://\(state.text)"),
              let host = url.host(),
              !host.isEmpty,
              host.split(separator: ".").count > 1 else {
          state.searchButtonDisabled = true
          state.searchableURL = nil
          return .none
        }
        state.searchButtonDisabled = false
        state.searchableURL = url
        Logger.info("Valid text: \(text)")
        return .none
      case .showQRCodeScan:
        state.destination = .qrCodeScan(.init())
        return .none
      case let .pasteURLChanged(url):
        guard url.scheme == "https",
              let host = url.host() else {
          return .none
        }
        return .send(.textChanged(host))
      case let .universalLinksURLChanged(url):
        guard let urlComponents = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let queryItems = urlComponents.queryItems,
              let encodedURL = queryItems.first(where: { $0.name == "encodedURL" })?.value else {
          return .none
        }
        Logger.debug("Universal Links set encodedURL: \(encodedURL)")
        guard let data = Data(base64Encoded: encodedURL),
              let plainURLString = String(data: data, encoding: .utf8) else {
          return .none
        }
        Logger.debug("Universal Links set plainURL: \(plainURLString)")
        guard let plainURL = URL(string: plainURLString),
              plainURL.scheme == "https",
              let host = plainURL.host() else {
          return .none
        }
        state.destination = nil
        return .send(.textChanged(host))
      case .showBeforeAdsAlertIfNeeded:
        guard !state.searchButtonDisabled,
              let url = state.searchableURL else { return .none }
        if state.isPremiumActive {
          return .send(.search(url))
        }
        state.destination = .alert(
          AlertState(
            title: {
              TextState("You can obtain the certificate data by watching an ad.")
            },
            actions: {
              ButtonState(
                role: .cancel,
                label: {
                  TextState("Cancel")
                },
              )
              ButtonState(
                action: .watch(url),
                label: {
                  TextState("Continue")
                },
              )
            },
          )
        )
        return .none
      case let .search(url):
        guard !state.searchButtonDisabled else {
          return .none
        }
        state.isLoading = true
        Logger.info("Start searching")
        return .run(
          operation: { [isPremiumActive = state.isPremiumActive] send in
            let x509 = try await search.fetchCertificates(url)
            if isPremiumActive, let host = url.host() {
              // プレミアムアカウントであれば履歴に保存する
              let searchHistory = SearchHistory(
                id: uuid.callAsFunction(),
                domain: host,
                x509: x509,
                createdAt: date.callAsFunction(),
              )
              try await database.addSearchHistory(searchHistory)
            }
            await send(.searchResponse(.success(x509)))
          },
          catch: { error, send in
            await send(.searchResponse(.failure(.search)))
            Logger.error("Failed searching: \(error)")
          }
        )
      case .toggleIntroductionShareExtension:
        state.isShareExtensionImageShow.toggle()
        return .none
      case .checkFirstExperience:
        guard state.isCheckFirstExperience else {
          return .none
        }
        state.isCheckFirstExperience = false
        return .run { send in
          let result = try await keyValueStore.getWasRequestReviewFinishFirstSearchExperience()
          await send(.checkFirstExperienceResponse(.success(result)))
        }
      case .displayedRequestReview:
        state.isRequestReview = false
        return .run { _ in
          try await keyValueStore.setWasRequestReviewFinishFirstSearchExperience(true)
        }
      case let .searchResponse(.success(certificates)):
        state.isLoading = false
        guard let url = state.searchableURL,
              let host = url.host(percentEncoded: false) else { return .none }
        state.destination = .searchResult(.init(domain: host, certificates: .init(uniqueElements: certificates)))
        Logger.info("Open SearchResult")
        return .none
      case .searchResponse(.failure):
        state.isLoading = false
        state.destination = .alert(
          AlertState(
            title: {
              TextState("Failed to obtain certificate")
            },
            actions: {
              ButtonState(
                label: {
                  TextState("Close")
                }
              )
            },
            message: {
              TextState("Please check or re-run the URL.")
            }
          )
        )
        return .none
      case let .checkFirstExperienceResponse(.success(result)):
        guard !result else { return .none }
        state.isRequestReview = true
        return .none
      case .checkFirstExperienceResponse(.failure):
        // do not enter
        return .none
      case .destination(.presented(.searchResult(.delegate(.showedSearchResultDetail)))):
        state.isCheckFirstExperience = true
        return .none
      case let .destination(.presented(.qrCodeScan(.delegate(.selectedHost(host))))):
        state.destination = nil
        return .send(.textChanged(host))
      case let .destination(.presented(.alert(.watch(url)))):
        Logger.info("Start load Ads")
        return .run(
          operation: { send in
            let result = try await rewardedInterstitialAd.show()
            guard result > 0 else {
              await send(.preloadRewardedAds)
              return
            }
            await send(.search(url))
            await send(.preloadRewardedAds)
          },
          catch: { _, send in
            await send(.preloadRewardedAds)
          }
        )
      case .destination:
        return .none
      }
    }
    .ifLet(\.$destination, action: \.destination)
  }
}

// MARK: - SearchReducer.Path.Destination Equatable
extension SearchReducer.Destination.State: Equatable {}

// MARK: - SearchReducer.Destination.CaseScope
public extension SearchReducer.Destination.CaseScope {
  static var _allCaseKeyPaths: [PartialCaseKeyPath<SearchReducer.Destination.CaseScope>] {
    [\.searchResult, \.qrCodeScan, \.alert]
  }

  var `case`: PartialCaseKeyPath<SearchReducer.Destination.CaseScope> {
    switch self {
    case .searchResult:
      \.searchResult
    case .qrCodeScan:
      \.qrCodeScan
    case .alert:
      \.alert
    }
  }
}

public struct SearchPage: View {
  // MARK: - Properties
  @Bindable public var store: StoreOf<SearchReducer>

  @FocusState private var isFocused: Bool
  @Environment(\.horizontalSizeClass)
  private var horizontalSizeClass
  @Environment(\.verticalSizeClass)
  private var verticalSizeClass
  @Environment(\.requestReview)
  private var requestReview
  @Dependency(\.adClient)
  private var adClient

  // MARK: - Body
  public var body: some View {
    NavigationStack(
      root: {
        form
          .navigationTitle("Check TLS/SSL Certificates")
          .navigationBarTitleDisplayMode(.inline)
          .navigationScrollEdgeEffectSoft()
          .toolbar(
            store: store,
            keyboardClose: {
              isFocused = false
            },
          )
          .keyboardSafeAreaInset(
            keyboardClose: {
              isFocused = false
            },
            isFocused: isFocused,
          )
          .onAppear {
            store.send(.checkFirstExperience)
          }
      },
    )
    .fullScreenCover(item: $store.scope(\.destination, action: \.destination).searchResult) { store in
      SearchResultPage(store: store)
    }
    .fullScreenCover(item: $store.scope(\.destination, action: \.destination).qrCodeScan) { store in
      QRCodeScanPage(store: store)
    }
    .onAppear {
      store.send(.onAppear)
    }
    .alert(
      $store.scope(\.destination, action: \.destination).alert,
      action: { action in
        if let action {
          store.send(.destination(.presented(.alert(action))))
        }
      },
    )
    .onOpenURL(perform: { url in
      store.send(.universalLinksURLChanged(url))
    })
    .onChange(of: store.isRequestReview, initial: false, { _, newValue in
      guard newValue else { return }
      requestReview()
      store.send(.displayedRequestReview)
    })
  }
}

// MARK: - Private method
private extension SearchPage {
  var form: some View {
    GeometryReader { proxy in
      Form {
        inputSection
        introductionShareExtensionSection(proxy: proxy)
        if !store.isPremiumActive {
          bottomAdBannerSection(proxy: proxy)
        }
      }
      .progress(store.isLoading)
    }
  }

  var inputSection: some View {
    Section(
      content: {
        HStack(alignment: .center, spacing: 0) {
          Text("https://")
            .padding(.horizontal, 8)
          Divider()
          HStack(alignment: .center, spacing: 0) {
            TextField(
              "example.com",
              text: $store.text.sending(\.textChanged)
            )
            .keyboardType(.URL)
            .textCase(.lowercase)
            .focused($isFocused)
            .padding(.horizontal, 8)
          }
        }
      },
      header: {
        Text("Enter the host you want to check")
          .padding(.top, 16)
      },
      footer: {
        HStack(alignment: .center, spacing: 12) {
          Button(
            action: {
              store.send(.showQRCodeScan)
            },
            label: {
              Label("QR", systemSymbol: .qrcode)
                .frame(maxHeight: .infinity)
                .backgroundStyle(Color.purple)
            },
          )
          .buttonBorderShape(.capsule)
          .buttonStyle(.borderedProminent)
          PasteButton(payloadType: URL.self) { urls in
            guard let url = urls.first else { return }
            Task { @MainActor in
              store.send(.pasteURLChanged(url))
            }
          }
          .buttonBorderShape(.capsule)
          .labelStyle(.titleAndIcon)
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, alignment: .center)
      },
    )
  }

  func introductionShareExtensionSection(proxy: GeometryProxy) -> some View {
    Section {
      VStack(alignment: .leading, spacing: 18) {
        VStack(alignment: .center, spacing: 8) {
          Text("App provides ShareExtension feature")
            .frame(maxWidth: .infinity, alignment: .leading)
          Divider()
          if store.isShareExtensionImageShow {
            VStack(alignment: .center, spacing: 12) {
              Text("Open a https site and open share sheet in Safari. Then tap '**CertsCheck**' logo.")
                .frame(maxWidth: .infinity, alignment: .leading)
              Image(.imgShareExtension)
                .resizable()
                .scaledToFit()
                .modifier {
                  if horizontalSizeClass == .regular && verticalSizeClass == .regular {
                    $0.frame(maxWidth: proxy.frame(in: .global).size.width * 0.3)
                  } else {
                    $0
                  }
                }
                .clipShape(RoundedRectangle(cornerSize: .init(width: 12, height: 12)))
            }
          }
          Button(
            action: {
              store.send(.toggleIntroductionShareExtension)
            },
            label: {
              Text(store.isShareExtensionImageShow ? "Close" : "About more")
                .frame(maxWidth: .infinity)
            }
          )
          .buttonStyle(BorderlessButtonStyle())
          .frame(height: 24)
          .frame(maxWidth: .infinity)
        }
      }
      .padding(.vertical, 8)
    }
  }

  @ViewBuilder
  func bottomAdBannerSection(proxy: GeometryProxy) -> some View {
    if let adUnitID = store.searchPageBottomBannerAdUnitID {
      Section {
        VStack(alignment: .center, spacing: 8) {
          Text("Advertisement")
            .font(.system(size: 14))
          let useInnerDisplay = horizontalSizeClass == .regular && verticalSizeClass == .regular
          let width = max((proxy.frame(in: .global).width - 20), 0) * (useInnerDisplay ? 0.6 : 1)
          adClient.make(adUnitID: adUnitID, width: width)
            .frame(maxWidth: .infinity)
        }
      }
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
    }
  }
}

private extension View {
  func toolbar(store: StoreOf<SearchReducer>, keyboardClose: @escaping () -> Void) -> some View {
    toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button(
          action: {
            keyboardClose()
            store.send(.showBeforeAdsAlertIfNeeded)
          },
          label: {
            Group {
              if #available(iOS 26.0, *) {
                Image(systemSymbol: .magnifyingglass)
              } else {
                Image(systemSymbol: .magnifyingglassCircle)
              }
            }
            .bold()
            .disabled(store.searchButtonDisabled)
          }
        )
      }
      ToolbarItemGroup(placement: .keyboard) {
        if #unavailable(iOS 26.0) {
          Spacer()
          Button(action: keyboardClose) {
            Text("Close")
              .bold()
          }
        }
      }
    }
  }

  func keyboardSafeAreaInset(keyboardClose: @escaping () -> Void, isFocused: Bool) -> some View {
    safeAreaInset(edge: .bottom) {
      if #available(iOS 26.0, *), isFocused {
        HStack(alignment: .center, spacing: 0) {
          Spacer()
            .frame(maxWidth: .infinity)
          Button(action: keyboardClose) {
            Text("Close")
              .bold()
              .foregroundStyle(Color(.label))
              .padding(12)
              .glassEffect()
          }
        }
        .padding(8)
      }
    }
  }
}

#Preview {
  SearchPage(
    store: .init(
      initialState: SearchReducer.State(),
      reducer: {
        SearchReducer()
      },
    ),
  )
}
