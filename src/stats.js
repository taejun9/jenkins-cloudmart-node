export function buildStats(orders) {
  const count = (status) =>
    orders.filter((order) => (order.status ?? "COMPLETED") === status).length;

  const active = orders.filter((order) => order.status !== "CANCELLED");

  return {
    totalOrders: orders.length,
    activeOrders: active.length,
    cancelledOrders: count("CANCELLED"),
    completedOrders: count("COMPLETED"),
    preparingOrders: count("PREPARING"),
    shippingOrders: count("SHIPPING"),
    deliveredOrders: count("DELIVERED"),
    netSales: active.reduce((sum, order) => sum + order.total, 0),
  };
}
