import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "applewatch")
                .font(.system(size: 48))
            Text("Apple Watchで使ってください")
                .font(.title2)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
    }
}
