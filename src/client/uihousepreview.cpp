/*
 * Copyright (c) 2010-2026 OTClient <https://github.com/edubart/otclient>
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
 * THE SOFTWARE.
 */

#include "uihousepreview.h"

#include "gameconfig.h"
#include "item.h"
#include "minimap.h"
#include "satellitemap.h"
#include "tile.h"
#include "framework/graphics/drawpoolmanager.h"
#include <framework/platform/platformwindow.h>
#include "framework/ui/uimanager.h"
#include <framework/core/clock.h>
#include <framework/core/eventdispatcher.h>
#include <algorithm>
#include <cmath>
#include <limits>

namespace {
struct PreviewFloorRange {
    int first;
    int last;
};

PreviewFloorRange getPreviewFloorRange(const int cameraFloor)
{
    const int maxFloor = g_gameConfig.getMapMaxZ();
    const int seaFloor = std::min<int>(g_gameConfig.getMapSeaFloor(), maxFloor);
    const int floor = std::clamp(cameraFloor, 0, maxFloor);

    // The selected layer is the top of the visible house stack. Floors below
    // it remain visible through openings. Keep surface and underground bands
    // separate when changing the camera layer.
    if (floor <= seaFloor)
        return { floor, seaFloor };

    const int range = g_gameConfig.getMapAwareUndergroundFloorRange();
    const int first = floor;
    const int last = std::min(floor + range, maxFloor);
    return { std::clamp(first, 0, maxFloor), std::clamp(last, 0, maxFloor) };
}

bool isPreviewFloorVisible(const int floor, const PreviewFloorRange range)
{
    return floor >= range.first && floor <= range.last;
}
} // namespace

float UIHousePreview::getPreviewFitScale()
{
    const int spriteSize = g_gameConfig.getSpriteSize();
    const Rect area = getPaddingRect().expanded(-2);
    if (spriteSize <= 0 || area.width() <= 0 || area.height() <= 0)
        return 0.f;

    // HousesInfoDialog.qml starts its viewport at 0.5 independently of
    // the house dimensions. Larger houses remain navigable by pan and zoom.
    return 0.5f;
}

int UIHousePreview::getPreviewTilePixelSize()
{
    const int spriteSize = g_gameConfig.getSpriteSize();
    const float fitScale = getPreviewFitScale();
    if (fitScale <= 0.f)
        return 0;
    const float scale = std::clamp(fitScale * m_zoomFactor, std::min(fitScale, 1.f / 16.f), 1.f);
    return std::max(1, static_cast<int>(std::round(spriteSize * scale)));
}

void UIHousePreview::drawSelf(const DrawPoolType drawPane)
{
    UIWidget::drawSelf(drawPane);

    if (drawPane != DrawPoolType::FOREGROUND || m_tiles.empty() || m_width <= 0 || m_height <= 0)
        return;

    const int spriteSize = g_gameConfig.getSpriteSize();
    if (spriteSize <= 0)
        return;

    const Rect area = getPaddingRect().expanded(-2);
    if (area.width() <= 0 || area.height() <= 0)
        return;

    // Keep the grid, sprites and surface on the same integer pixel step.
    const int tilePixelSize = getPreviewTilePixelSize();
    if (tilePixelSize <= 0)
        return;
    const Point panPixels(static_cast<int>(std::round((m_panOffset.x + m_centerOffset.x) * tilePixelSize)),
                          static_cast<int>(std::round((m_panOffset.y + m_centerOffset.y) * tilePixelSize)));
    const float tilePixels = static_cast<float>(tilePixelSize);
    const float scale = tilePixels / static_cast<float>(spriteSize);
    const Point origin = area.center();

    // Preserve the surrounding UI and surface layers before drawing house sprites.
    g_drawPool.flush();
    if (m_hasMapPosition) {
        const int surfaceX = std::clamp(m_cameraPosition.x + m_cameraPosition.z - m_selectedFloor, 0, 65535);
        const int surfaceY = std::clamp(m_cameraPosition.y + m_cameraPosition.z - m_selectedFloor, 0, 65535);
        const Position surfaceCenter(surfaceX, surfaceY, static_cast<uint8_t>(m_selectedFloor));
        const PointF surfaceOffset(panPixels.x, panPixels.y);
        const auto previousDrawOrder = g_drawPool.getDrawOrder();
        g_drawPool.setDrawOrder(DrawOrder::FIRST);
        g_drawPool.setOpacity(0.8f);
        // Surface imagery and underground map tiles share the house projection.
        if (m_selectedFloor <= g_gameConfig.getMapSeaFloor())
            g_satelliteMap.draw(area, surfaceCenter, tilePixels, Color::white, 1.f, surfaceOffset, true);
        else if (g_satelliteMap.hasMinimapChunksForFloor(m_selectedFloor))
            g_satelliteMap.drawStaticMinimap(area, surfaceCenter, tilePixels, Color::white, surfaceOffset);
        else {
            // The native underground view uses the locally discovered minimap.
            // Move its world anchor by whole tiles and retain the pixel remainder.
            const int shiftX = static_cast<int>(std::round(static_cast<float>(panPixels.x) / tilePixels));
            const int shiftY = static_cast<int>(std::round(static_cast<float>(panPixels.y) / tilePixels));
            const int centerX = std::clamp(static_cast<int>(surfaceCenter.x) - shiftX, 0, 65535);
            const int centerY = std::clamp(static_cast<int>(surfaceCenter.y) - shiftY, 0, 65535);
            const Point remainder(panPixels.x + (centerX - surfaceCenter.x) * tilePixelSize,
                                  panPixels.y + (centerY - surfaceCenter.y) * tilePixelSize);
            g_minimap.draw(area, Position(centerX, centerY, static_cast<uint8_t>(m_selectedFloor)),
                           tilePixels, Color::black, remainder);
        }
        g_drawPool.resetOpacity();
        g_drawPool.flush();
        g_drawPool.setDrawOrder(previousDrawOrder);
    }

    const float oldScaleFactor = g_drawPool.getScaleFactor();
    const Rect oldClipRect = g_drawPool.getClipRect();
    g_drawPool.setClipRect(oldClipRect.isEmpty() ? area : area.intersection(oldClipRect));
    // Draw tiles in the same screen coordinate space used by SatelliteMap.
    // A draw-pool matrix here only transforms the item sprites; the satellite
    // chunks are already positioned in screen space, so mixing the two spaces
    // causes the house layer to drift or disappear from the preview.
    g_drawPool.setScaleFactor(scale);

    int drawnFloor = -1;
    const auto visibleFloors = getPreviewFloorRange(m_selectedFloor);
    for (const auto& tile : m_tiles) {
        const Position pos = tile->getPosition();
        if (!isPreviewFloorVisible(pos.z, visibleFloors))
            continue;
        // MapView flushes after each floor so upper-floor ground cannot be
        // drawn behind lower-floor walls by the draw-order buckets.
        if (drawnFloor != pos.z) {
            if (drawnFloor != -1)
                g_drawPool.flush();
            drawnFloor = pos.z;
        }
        const int projectedX = static_cast<int>(pos.x) - m_cameraPosition.x + pos.z - m_cameraPosition.z;
        const int projectedY = static_cast<int>(pos.y) - m_cameraPosition.y + pos.z - m_cameraPosition.z;
        tile->drawPreview(Point(origin.x + panPixels.x + projectedX * tilePixels,
                                origin.y + panPixels.y +
                                    projectedY * tilePixels), Otc::DrawThings);
    }

    g_drawPool.flush();
    g_drawPool.setScaleFactor(oldScaleFactor);
    g_drawPool.setClipRect(oldClipRect);
}

bool UIHousePreview::onMousePress(const Point& mousePos, const Fw::MouseButton button)
{
    if (button == Fw::MouseLeftButton && getPaddingRect().contains(mousePos)) {
        m_dragging = true;
        m_dragMoved = false;
        m_dragStartPosition = mousePos;
        m_lastMousePosition = mousePos;
        grabMouse();
        return true;
    }
    return UIWidget::onMousePress(mousePos, button);
}

bool UIHousePreview::onMouseMove(const Point& mousePos, const Point& mouseMoved)
{
    if (m_dragging) {
        // The native viewport starts dragging only after a three-pixel threshold.
        // Retain the press position until then so the first movement is complete.
        const Point distance = mousePos - m_dragStartPosition;
        if (!m_dragMoved && std::abs(distance.x) <= 3 && std::abs(distance.y) <= 3)
            return true;
        m_dragMoved = true;
        const int tileSize = getPreviewTilePixelSize();
        if (tileSize > 0) {
            const Point delta = mousePos - m_lastMousePosition;
            m_panOffset.x = std::clamp(m_panOffset.x + static_cast<float>(delta.x) / tileSize, -65535.f, 65535.f);
            m_panOffset.y = std::clamp(m_panOffset.y + static_cast<float>(delta.y) / tileSize, -65535.f, 65535.f);
        }
        m_lastMousePosition = mousePos;
        repaint();
        return true;
    }
    return UIWidget::onMouseMove(mousePos, mouseMoved);
}

bool UIHousePreview::onMouseRelease(const Point& mousePos, const Fw::MouseButton button)
{
    if (button == Fw::MouseLeftButton && m_dragging) {
        m_dragging = false;
        m_dragMoved = false;
        ungrabMouse();
        return true;
    }
    return UIWidget::onMouseRelease(mousePos, button);
}

bool UIHousePreview::onMouseWheel(const Point& mousePos, const Fw::MouseWheelDirection direction)
{
    if (getPaddingRect().contains(mousePos) && (direction == Fw::MouseWheelUp || direction == Fw::MouseWheelDown)) {
        const int step = direction == Fw::MouseWheelUp ? 1 : -1;
        if (g_window.getKeyboardModifiers() & Fw::KeyboardShiftModifier) {
            const int oldFloor = m_selectedFloor;
            setPreviewFloor(oldFloor - step);
            if (oldFloor != m_selectedFloor)
                callLuaField("onPreviewFloorChange", m_selectedFloor);
        } else {
            zoomPreviewAt(step, mousePos);
        }
        return true;
    }
    return UIWidget::onMouseWheel(mousePos, direction);
}

void UIHousePreview::clearPreview()
{
    m_tiles.clear();
    m_width = 0;
    m_height = 0;
    m_floors = 0;
    m_selectedFloor = 7;
    ++m_zoomGeneration;
    m_zoomFactor = 1.f;
    m_targetZoomFactor = 1.f;
    m_mapPosition = Position{};
    m_cameraPosition = Position{};
    m_homeCameraPosition = Position{};
    m_hasMapPosition = false;
    m_panOffset = {};
    m_centerOffset = {};
    m_fitWidth = 0;
    m_fitHeight = 0;
}

void UIHousePreview::setPreviewSize(const int width, const int height, const int floors)
{
    // Selecting another house moves the camera but retains the user's zoom.
    const float zoom = m_targetZoomFactor;
    clearPreview();
    m_zoomFactor = zoom;
    m_targetZoomFactor = zoom;
    if (width < 1 || width > 65535 || height < 1 || height > 65535 ||
        floors < 1 || floors > 16 ||
        static_cast<int64_t>(width) * height * floors > std::numeric_limits<int>::max())
        return;
    m_width = width;
    m_height = height;
    m_floors = floors;
}

void UIHousePreview::setPreviewMapPosition(const int x, const int y, const int z)
{
    if (x < 0 || x > 65535 || y < 0 || y > 65535 || z < 0 || z > 15) {
        m_hasMapPosition = false;
        return;
    }

    m_mapPosition = Position(x, y, static_cast<uint8_t>(z));
    m_cameraPosition = Position(std::min(x + m_width / 2, 65535), std::min(y + m_height / 2, 65535), static_cast<uint8_t>(z));
    m_homeCameraPosition = m_cameraPosition;
    m_hasMapPosition = true;
    m_selectedFloor = z;
}

void UIHousePreview::setPreviewCameraPosition(const int x, const int y, const int z)
{
    if (x < 0 || x > 65535 || y < 0 || y > 65535 || z < 0 || z > 15)
        return;
    m_cameraPosition = Position(x, y, static_cast<uint8_t>(z));
    m_homeCameraPosition = m_cameraPosition;
    setPreviewFloor(z);
}

void UIHousePreview::fitPreview()
{
    if (!m_hasMapPosition || m_tiles.empty())
        return;

    // The native house view places its camera at the house's stored position.
    // Fit the visible fields around that anchor without moving the camera.
    int minX = std::numeric_limits<int>::max(), minY = minX;
    int maxX = std::numeric_limits<int>::min(), maxY = maxX;
    const int floor = m_cameraPosition.z;
    const auto visibleFloors = getPreviewFloorRange(m_selectedFloor);
    for (const auto& tile : m_tiles) {
        const Position pos = tile->getPosition();
        if (!isPreviewFloorVisible(pos.z, visibleFloors))
            continue;
        const int x = pos.x + pos.z - floor;
        const int y = pos.y + pos.z - floor;
        minX = std::min(minX, x);
        minY = std::min(minY, y);
        maxX = std::max(maxX, x);
        maxY = std::max(maxY, y);
    }
    if (minX > maxX || minY > maxY)
        return;

    m_fitWidth = 2 * std::max(std::abs(minX - m_cameraPosition.x), std::abs(maxX + 1 - m_cameraPosition.x));
    m_fitHeight = 2 * std::max(std::abs(minY - m_cameraPosition.y), std::abs(maxY + 1 - m_cameraPosition.y));
    repaint();
}

void UIHousePreview::centerPreviewOnTiles()
{
    if (!m_hasMapPosition || m_tiles.empty())
        return;

    // Center the projected tile bounds for world profiles whose map differs
    // from the native catalog. The same offset moves the surface and sprites.
    int minX = std::numeric_limits<int>::max(), minY = minX;
    int maxX = std::numeric_limits<int>::min(), maxY = maxX;
    const int floor = m_cameraPosition.z;
    const auto visibleFloors = getPreviewFloorRange(m_selectedFloor);
    for (const auto& tile : m_tiles) {
        const Position pos = tile->getPosition();
        if (!isPreviewFloorVisible(pos.z, visibleFloors))
            continue;
        const int x = pos.x + pos.z - floor;
        const int y = pos.y + pos.z - floor;
        minX = std::min(minX, x);
        minY = std::min(minY, y);
        maxX = std::max(maxX, x);
        maxY = std::max(maxY, y);
    }
    if (minX > maxX || minY > maxY)
        return;

    m_centerOffset = PointF(m_cameraPosition.x - (minX + maxX + 1) * 0.5f,
                            m_cameraPosition.y - (minY + maxY + 1) * 0.5f);
    m_fitWidth = maxX - minX + 1;
    m_fitHeight = maxY - minY + 1;
    repaint();
}

void UIHousePreview::setPreviewFloor(const int floor)
{
    if (!m_hasMapPosition)
        return;
    // The house slider is bounded by the stored extent, including houses
    // that span the surface and underground floors.
    const int minFloor = m_mapPosition.z;
    const int maxFloor = std::min(minFloor + m_floors - 1, static_cast<int>(g_gameConfig.getMapMaxZ()));
    if (maxFloor < minFloor)
        return;
    const int targetFloor = std::clamp(floor, minFloor, maxFloor);
    if (targetFloor != m_selectedFloor) {
        // WorldMapCameraViewport::translateToLayer preserves the same map
        // point while changing layers by moving one tile per floor in X/Y.
        // Keep the camera and house tiles in the same projected coordinate
        // space as MapView when the floor selector changes.
        const int floorDelta = static_cast<int>(m_cameraPosition.z) - targetFloor;
        m_cameraPosition.x = std::clamp(m_cameraPosition.x + floorDelta, 0, 65535);
        m_cameraPosition.y = std::clamp(m_cameraPosition.y + floorDelta, 0, 65535);
        m_cameraPosition.z = static_cast<uint8_t>(targetFloor);
        m_selectedFloor = targetFloor;
    }
    repaint();
}

void UIHousePreview::changePreviewZoom(const int steps)
{
    zoomPreviewAt(steps, getPaddingRect().expanded(-2).center());
}

void UIHousePreview::zoomPreviewAt(const int steps, const Point& anchor)
{
    if (steps == 0)
        return;
    const float fitScale = getPreviewFitScale();
    if (fitScale <= 0.f || getPreviewTilePixelSize() <= 0)
        return;

    // The native viewport animates toward a separately accumulated target.
    // A second wheel event must build on that target even during animation.
    const float minZoom = std::min(fitScale, 1.f / 16.f) / fitScale;
    const float maxZoom = 1.f / fitScale;
    const float target = std::clamp(m_targetZoomFactor * (steps > 0 ? 2.f : 0.5f), minZoom, maxZoom);
    if (target == m_targetZoomFactor)
        return;

    m_targetZoomFactor = target;
    m_zoomStartFactor = m_zoomFactor;
    m_zoomStartTicks = g_clock.millis();
    m_zoomAnchor = anchor;
    const uint64_t generation = ++m_zoomGeneration;
    advancePreviewZoom(generation);
}

void UIHousePreview::setDisplayedZoom(const float zoom, const Point& anchor)
{
    const int oldTileSize = getPreviewTilePixelSize();
    m_zoomFactor = zoom;
    const int newTileSize = getPreviewTilePixelSize();
    if (oldTileSize > 0 && newTileSize > 0 && oldTileSize != newTileSize) {
        const Point delta = anchor - getPaddingRect().expanded(-2).center();
        const float correction = 1.f / newTileSize - 1.f / oldTileSize;
        m_panOffset.x = std::clamp(m_panOffset.x + delta.x * correction, -65535.f, 65535.f);
        m_panOffset.y = std::clamp(m_panOffset.y + delta.y * correction, -65535.f, 65535.f);
    }
    repaint();
}

void UIHousePreview::advancePreviewZoom(const uint64_t generation)
{
    if (generation != m_zoomGeneration || isDestroyed())
        return;

    constexpr float duration = 250.f;
    const float progress = std::clamp(static_cast<float>(g_clock.millis() - m_zoomStartTicks) / duration, 0.f, 1.f);
    setDisplayedZoom(m_zoomStartFactor + (m_targetZoomFactor - m_zoomStartFactor) * progress, m_zoomAnchor);
    if (progress >= 1.f)
        return;

    const std::weak_ptr<UIHousePreview> weak = static_self_cast<UIHousePreview>();
    g_dispatcher.scheduleEvent([weak, generation] {
        if (const auto preview = weak.lock())
            preview->advancePreviewZoom(generation);
    }, 16);
}

void UIHousePreview::panPreview(const int x, const int y)
{
    m_panOffset.x = std::clamp(m_panOffset.x - std::clamp(x, -1, 1), -65535.f, 65535.f);
    m_panOffset.y = std::clamp(m_panOffset.y - std::clamp(y, -1, 1), -65535.f, 65535.f);
    repaint();
}

void UIHousePreview::panPreviewPixels(const int x, const int y)
{
    const int tileSize = getPreviewTilePixelSize();
    if (tileSize <= 0)
        return;
    m_panOffset.x = std::clamp(m_panOffset.x - std::clamp(x, -1, 1) * 10.f / tileSize, -65535.f, 65535.f);
    m_panOffset.y = std::clamp(m_panOffset.y - std::clamp(y, -1, 1) * 10.f / tileSize, -65535.f, 65535.f);
    repaint();
}

void UIHousePreview::centerPreview()
{
    if (!m_hasMapPosition)
        return;

    // Native centerHouse reselects the house, restoring its camera floor
    // and position while retaining the viewport zoom.
    m_panOffset = {};
    setPreviewFloor(m_homeCameraPosition.z);
    m_cameraPosition = m_homeCameraPosition;
    repaint();
}

void UIHousePreview::resetPreviewNavigation()
{
    m_panOffset = {};
    ++m_zoomGeneration;
    m_zoomFactor = 1.f;
    m_targetZoomFactor = 1.f;
    centerPreview();
}

bool UIHousePreview::addPreviewTile(const int index, const std::vector<int>& itemIds, const std::vector<int>& subTypes, const std::vector<int>& subTypeKinds, const int floor)
{
    const int floorTileCount = m_width * m_height;
    if (m_width <= 0 || m_height <= 0 || floorTileCount <= 0 || index < 0 ||
        index >= floorTileCount * m_floors || floor < 0 || floor > g_gameConfig.getMapMaxZ())
        return false;

    // Match the official world-map materializer: Y advances through the
    // extent's second dimension, then X, then the floor plane. All house
    // areas use increasing world-floor values.
    const int tileIndex = index % floorTileCount;
    const int x = tileIndex / m_height;
    const int y = tileIndex % m_height;
    if (!m_hasMapPosition || floor != m_mapPosition.z + index / floorTileCount)
        return false;
    // Item patterns depend on world coordinates. Local preview coordinates
    // select different floor and wall variants for many multi-pattern items.
    const int worldX = m_mapPosition.x + x;
    const int worldY = m_mapPosition.y + y;
    if (!m_hasMapPosition || worldX > 65535 || worldY > 65535)
        return false;
    auto tile = std::make_shared<Tile>(Position(worldX, worldY, static_cast<uint8_t>(floor)));
    std::vector<ItemPtr> items;
    items.reserve(itemIds.size());
    for (size_t i = 0; i < itemIds.size(); ++i) {
        const int itemId = itemIds[i];
        if (itemId <= 0 || itemId > 65535)
            continue;
        const auto item = Item::create(itemId);
        if (!item->isValid())
            continue;
        // AppearanceInstance field 101 carries a cumulative count and field
        // 102 a liquid type. Apply each only to its matching appearance.
        if (i < subTypes.size() && i < subTypeKinds.size() && subTypes[i] >= 0 && subTypes[i] <= 255) {
            const bool count = subTypeKinds[i] == 101 && item->isStackable();
            const bool liquid = subTypeKinds[i] == 102 && (item->isFluidContainer() || item->isSplash());
            if (count || liquid)
                item->setCountOrSubType(subTypes[i]);
        }
        items.push_back(item);
    }

    // Static fields can interleave render layers. Sort by the client stack
    // priority while preserving the source order within each layer.
    std::stable_sort(items.begin(), items.end(), [](const ItemPtr& left, const ItemPtr& right) {
        return left->getStackPriority() < right->getStackPriority();
    });
    for (const auto& item : items)
        tile->addPreviewThing(item);

    // Hangable sprites use the wall hooks of their own tile, not the live
    // game map. Resolve them after all items in the preview tile are added.
    for (const auto& thing : tile->getThings()) {
        if (thing->isItem())
            thing->static_self_cast<Item>()->updatePatterns(tile.get());
    }

    if (tile->isEmpty())
        return false;
    {
        // MapView collects static tiles in ascending diagonal order. Its reverse
        // batch path is only used when a neighboring tile has a walking creature;
        // house previews are static and must retain the normal ascending order.
        const auto tileOrder = [](const TilePtr& left, const TilePtr& right) {
            const Position leftPos = left->getPosition();
            const Position rightPos = right->getPosition();
            if (leftPos.z != rightPos.z)
                return leftPos.z > rightPos.z;
            const int leftDiagonal = leftPos.x + leftPos.y;
            const int rightDiagonal = rightPos.x + rightPos.y;
            if (leftDiagonal != rightDiagonal)
                return leftDiagonal < rightDiagonal;
            return leftPos.x < rightPos.x;
        };
        const auto insertionPoint = std::lower_bound(m_tiles.begin(), m_tiles.end(), tile, tileOrder);
        m_tiles.insert(insertionPoint, std::move(tile));
    }
    return true;
}
