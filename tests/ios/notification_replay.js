// Test adapter only. The native Swift harness owns all screen content.
import * as Even from "./sdk.js";

const live = location.search === "?paired";
const pages = live ? null : await (await fetch("./pages.json")).json();
const bridge = await Even.waitForEvenAppBridge();
let index = 0;
let busy = false;

function fields({containerId, isEventCapture, ...rest}) {
  return {...rest, containerID: containerId, isEventCapture: Number(!!isEventCapture)};
}

async function render(page) {
  busy = true;
  const textObject = page.textObjects.map(t => new Even.TextContainerProperty(fields(t)));
  const imageObject = page.imageObjects.map(({png, containerId, ...i}) =>
    new Even.ImageContainerProperty({...i, containerID: containerId}));
  const listObject = page.listObjects.map(({itemContainer, ...list}) => {
    const names = itemContainer.itemNames;
    return new Even.ListContainerProperty({
      ...fields(list),
      itemContainer: new Even.ListItemContainerProperty({
        itemCount: names.length, itemName: names, itemWidth: itemContainer.itemWidth ?? 0,
        isItemSelectBorderEn: Number(!!itemContainer.isItemSelectBorderEnabled)
      })
    });
  });
  const containerTotalNum = textObject.length + listObject.length + imageObject.length;
  const options = {textObject, imageObject, listObject, containerTotalNum};
  const items = page.menu?.items ?? [];
  if (items.length) {
    options.menuObject = new Even.MenuContainerProperty({
      menuItems: items.map(m => new Even.MenuItemProperty({itemID: m.itemId, itemName: m.itemName}))
    });
  }
  const result = index === 0
    ? await bridge.createStartUpPageContainer(new Even.CreateStartUpPageContainer(options))
    : await bridge.rebuildPageContainer(new Even.RebuildPageContainer(options));
  if (result !== 0 && result !== true) throw new Error("Page rejected: " + result);
  for (const image of page.imageObjects) {
    if (!image.png) continue;
    await bridge.updateImageRawData(new Even.ImageRawDataUpdate({
      containerID: image.containerId, containerName: image.containerName,
      imageData: Array.from(atob(image.png), ch => ch.charCodeAt(0))
    }));
  }
  console.log("joat-painted-" + index + "-done");
  index++;
  busy = false;
}
if (live) {
  bridge.onEvenHubEvent(e => {
    if (busy) return;
    const report = name => console.log("joat-input-" + index + "-" + name);
    if (e.menuItemClickEvent) {
      report("menuItemClick:" + e.menuItemClickEvent.itemID);
      return;
    }
    const touch = e.textEvent ?? e.listEvent ?? e.sysEvent;
    if (!touch) return;
    // The protobuf defaults for click and the first row can both be omitted.
    const name = {0: "click", 1: "scrollUp", 2: "scrollDown", 3: "doubleClick",
                  9: "longPress", 10: "longPressRelease"}[touch.eventType ?? 0];
    if (name === "click" && e.listEvent) report("click:" + (touch.currentSelectItemIndex ?? 0));
    else if (name) report(name);
  });
  for (;;) {
    const response = await fetch("./frame?index=" + index, {cache: "no-store"});
    if (response.status === 204) continue;
    if (!response.ok) throw new Error("Frame endpoint failed");
    try { await render(await response.json()); }
    catch (e) { console.error("joat-error", String(e)); break; }
  }
} else {
  bridge.onEvenHubEvent(() => {
    if (!busy && index < pages.length) render(pages[index]).catch(e => console.error("joat-error", String(e)));
  });
  await render(pages[index]);
}
