import Foundation
import FoundationModels

let model = SystemLanguageModel.default
guard case .available = model.availability else {
  FileHandle.standardError.write("unavailable: \(model.availability)\n".data(using: .utf8)!)
  exit(2)
}

let arguments = CommandLine.arguments
let instructions = arguments.count > 1 ? arguments[1] : ""
let maxTokens = arguments.count > 2 ? Int(arguments[2]) ?? 32 : 32
let prompt = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)

do {
  let session = LanguageModelSession(instructions: instructions)
  let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: maxTokens)
  print(try await session.respond(to: prompt, options: options).content)
} catch {
  FileHandle.standardError.write("\(error)\n".data(using: .utf8)!)
  exit(1)
}
