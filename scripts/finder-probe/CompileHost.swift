// A compilation/signature fixture only. It does not publish preferences,
// register extensions, launch Finder, or implement the main CloudMount app.
@main
enum CompileHost {
    static func main() { print("CloudMount Finder compile-only host fixture") }
}
