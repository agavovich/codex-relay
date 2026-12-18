import SwiftUI

// Select the State property wrapper explicitly. Some Command Line Tools SDKs
// also declare a @State macro without shipping the SwiftUIMacros plugin.
typealias ViewState<Value> = SwiftUI.State<Value>
