//
//  PixelObjectSnapper.swift
//  Snapzy
//
//  PixelSnap-style object bounds: flood-fill background from the search
//  corners, then return the tight box of the largest remaining object.
//

import CoreGraphics
import Foundation

enum PixelObjectSnapper: Sendable {
  struct Options: Equatable, Sendable {
    /// Maximum per-channel RGB delta the ladder is allowed to try.
    /// Keep this well below a "eat the object" threshold so similar-colored
    /// subjects still snap instead of being classified as background.
    var colorTolerance: UInt8 = 64
    /// Tried in order; the first pass that finds a distinct inset object wins.
    /// Walking up from a tight match peels noisy backgrounds without starting
    /// at a tolerance so high that the subject itself floods away.
    var colorToleranceLadder: [UInt8] = [18, 26, 36, 48, 64]
    var minSide: Int = 4
    var minArea: Int = 16
    /// If remaining content covers this much of the search rect, treat it as
    /// "no distinct object" and leave the original selection alone.
    var fullFillRatio: CGFloat = 0.97
    var maxAnalysisDimension: Int = 512
  }

  /// Tight object box inside `searchRect`, in the image's top-left pixel space.
  /// Returns nil when no distinct inset object is found.
  nonisolated static func objectBounds(
    in image: CGImage,
    searchRect: CGRect,
    options: Options = Options()
  ) -> CGRect? {
    let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let clamped = searchRect.integral.intersection(imageBounds)
    guard clamped.width >= CGFloat(options.minSide),
          clamped.height >= CGFloat(options.minSide) else { return nil }

    guard let cropped = image.cropping(to: clamped) else { return nil }

    let downscale = min(
      1,
      CGFloat(options.maxAnalysisDimension) / CGFloat(max(cropped.width, cropped.height))
    )
    let analysisWidth = max(2, Int((CGFloat(cropped.width) * downscale).rounded()))
    let analysisHeight = max(2, Int((CGFloat(cropped.height) * downscale).rounded()))
    guard let pixels = rasterize(cropped, width: analysisWidth, height: analysisHeight) else {
      return nil
    }

    let ladder = options.colorToleranceLadder.filter { $0 <= options.colorTolerance }
    let tolerances = ladder.isEmpty ? [options.colorTolerance] : ladder

    var fallback: CGRect?
    for tolerance in tolerances {
      var pass = options
      pass.colorTolerance = tolerance
      guard let local = tightBounds(
        pixels: pixels,
        width: analysisWidth,
        height: analysisHeight,
        options: pass
      ) else { continue }

      let mapped = mapBounds(
        local,
        analysisWidth: analysisWidth,
        analysisHeight: analysisHeight,
        clamped: clamped
      )
      guard let mapped,
            mapped.width >= CGFloat(options.minSide),
            mapped.height >= CGFloat(options.minSide) else { continue }

      if isDistinctInset(mapped, in: clamped, ratio: options.fullFillRatio) {
        return mapped
      }
      fallback = mapped
    }

    return fallback
  }

  // MARK: - Rasterization

  private nonisolated static func rasterize(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let didDraw = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
      guard let baseAddress = rawBuffer.baseAddress,
            let context = CGContext(
              data: baseAddress,
              width: width,
              height: height,
              bitsPerComponent: 8,
              bytesPerRow: bytesPerRow,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: bitmapInfo
            ) else { return false }
      context.interpolationQuality = .none
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    return didDraw ? pixels : nil
  }

  // MARK: - Flood fill + largest component

  private nonisolated static func tightBounds(
    pixels: [UInt8],
    width: Int,
    height: Int,
    options: Options
  ) -> CGRect? {
    let count = width * height
    var isBackground = [UInt8](repeating: 0, count: count)
    let corners = [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)]
    for corner in corners {
      floodFill(
        pixels: pixels,
        isBackground: &isBackground,
        width: width,
        height: height,
        startX: corner.0,
        startY: corner.1,
        tolerance: options.colorTolerance
      )
    }

    guard let component = largestContentComponent(
      isBackground: isBackground,
      width: width,
      height: height
    ) else { return nil }

    guard component.count >= options.minArea,
          component.rect.width >= CGFloat(options.minSide),
          component.rect.height >= CGFloat(options.minSide) else { return nil }

    let fillRatio = CGFloat(component.count) / CGFloat(count)
    if fillRatio >= options.fullFillRatio { return nil }

    return component.rect
  }

  private nonisolated static func largestContentComponent(
    isBackground: [UInt8],
    width: Int,
    height: Int
  ) -> (rect: CGRect, count: Int)? {
    let count = width * height
    var seen = [UInt8](repeating: 0, count: count)
    var bestCount = 0
    var best = CGRect.null

    for y in 0..<height {
      let row = y * width
      for x in 0..<width {
        let start = row + x
        if isBackground[start] != 0 || seen[start] != 0 { continue }

        var stack = [start]
        seen[start] = 1
        var minX = x
        var minY = y
        var maxX = x
        var maxY = y
        var componentCount = 0

        while !stack.isEmpty {
          let index = stack.removeLast()
          componentCount += 1
          let cx = index % width
          let cy = index / width
          if cx < minX { minX = cx }
          if cy < minY { minY = cy }
          if cx > maxX { maxX = cx }
          if cy > maxY { maxY = cy }

          let neighbors = [
            cx > 0 ? index - 1 : -1,
            cx + 1 < width ? index + 1 : -1,
            cy > 0 ? index - width : -1,
            cy + 1 < height ? index + width : -1,
          ]
          for neighbor in neighbors where neighbor >= 0 {
            if seen[neighbor] != 0 || isBackground[neighbor] != 0 { continue }
            seen[neighbor] = 1
            stack.append(neighbor)
          }
        }

        if componentCount > bestCount {
          bestCount = componentCount
          best = CGRect(
            x: minX,
            y: minY,
            width: maxX - minX + 1,
            height: maxY - minY + 1
          )
        }
      }
    }

    guard bestCount > 0, !best.isNull else { return nil }
    return (best, bestCount)
  }

  private nonisolated static func mapBounds(
    _ local: CGRect,
    analysisWidth: Int,
    analysisHeight: Int,
    clamped: CGRect
  ) -> CGRect? {
    guard analysisWidth > 0, analysisHeight > 0 else { return nil }
    let scaleX = clamped.width / CGFloat(analysisWidth)
    let scaleY = clamped.height / CGFloat(analysisHeight)
    return CGRect(
      x: clamped.minX + local.minX * scaleX,
      y: clamped.minY + local.minY * scaleY,
      width: local.width * scaleX,
      height: local.height * scaleY
    ).integral.intersection(clamped)
  }

  private nonisolated static func isDistinctInset(
    _ box: CGRect,
    in search: CGRect,
    ratio: CGFloat
  ) -> Bool {
    let searchArea = max(search.width * search.height, 1)
    let boxArea = box.width * box.height
    guard boxArea / searchArea <= ratio else { return false }
    return box.minX > search.minX
      || box.minY > search.minY
      || box.maxX < search.maxX
      || box.maxY < search.maxY
  }

  private nonisolated static func floodFill(
    pixels: [UInt8],
    isBackground: inout [UInt8],
    width: Int,
    height: Int,
    startX: Int,
    startY: Int,
    tolerance: UInt8
  ) {
    let startIndex = startY * width + startX
    if isBackground[startIndex] != 0 { return }

    let refOffset = startIndex * 4
    let refR = pixels[refOffset]
    let refG = pixels[refOffset + 1]
    let refB = pixels[refOffset + 2]
    let limit = Int(tolerance)

    var stack = [startIndex]
    isBackground[startIndex] = 1

    while !stack.isEmpty {
      let index = stack.removeLast()
      let x = index % width
      let y = index / width
      let neighbors = [
        x > 0 ? index - 1 : -1,
        x + 1 < width ? index + 1 : -1,
        y > 0 ? index - width : -1,
        y + 1 < height ? index + width : -1,
      ]
      for neighbor in neighbors where neighbor >= 0 {
        if isBackground[neighbor] != 0 { continue }
        let offset = neighbor * 4
        if abs(Int(pixels[offset]) - Int(refR)) > limit { continue }
        if abs(Int(pixels[offset + 1]) - Int(refG)) > limit { continue }
        if abs(Int(pixels[offset + 2]) - Int(refB)) > limit { continue }
        isBackground[neighbor] = 1
        stack.append(neighbor)
      }
    }
  }
}
