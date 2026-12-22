import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    let appDelegate = UIApplication.shared.delegate as? AppDelegate
    var nonFileLaunchURL: URL? = nil
    for ctx in connectionOptions.urlContexts {
      if ctx.url.isFileURL {
        appDelegate?.handleIncomingSharedFile(url: ctx.url)
      } else if nonFileLaunchURL == nil {
        nonFileLaunchURL = ctx.url
      }
    }
    appDelegate?.sceneWillConnect(window: window, launchURL: nonFileLaunchURL)
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    guard let appDelegate = UIApplication.shared.delegate as? AppDelegate else { return }
    for context in URLContexts {
      if context.url.isFileURL {
        appDelegate.handleIncomingSharedFile(url: context.url)
      } else {
        _ = appDelegate.application(UIApplication.shared, open: context.url, options: [:])
      }
    }
  }
}
