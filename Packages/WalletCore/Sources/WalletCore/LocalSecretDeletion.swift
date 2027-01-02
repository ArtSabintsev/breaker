import Foundation

/// Decides whether a failed local secret delete can be treated as already gone.
///
/// A thrown read is not proof that the secret was deleted. Only a successful
/// load that finds nothing confirms the secret is gone.
public enum LocalSecretDeletion {
    public static func secretStillPresent(loadThrew: Bool, loadedSecret: Bool) -> Bool {
        if loadThrew { return true }
        return loadedSecret
    }
}
