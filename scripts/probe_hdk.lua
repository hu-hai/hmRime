import("detect.sdks.find_hdk")
local candidates = {
  [[D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\native]],
  [[D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony]],
}
for _, p in ipairs(candidates) do
  print("isdir=" .. tostring(os.isdir(p)) .. "  " .. p)
  local h = find_hdk(p, {force = true, verbose = true})
  if h then
    print("  sdkdir=" .. tostring(h.sdkdir))
    print("  bindir=" .. tostring(h.bindir))
    print("  sysroot=" .. tostring(h.sysroot))
  else
    print("  NIL")
  end
end
