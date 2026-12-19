// SPDX-License-Identifier: Apache-2.0
import { yahooProvider } from "../../src/data/yahoo/provider.js";
const provider=yahooProvider();
const quote=provider.capabilities.quotes;
if(!quote)throw Error("Yahoo quote capability is absent");
const r=await quote.quote("AAPL",{signal:AbortSignal.timeout(12000)});
if(typeof r.price!=="number"||!(r.price>0))throw Error("Public source did not supply a positive price");
console.log("PASS: upstream Yahoo provider returned a real AAPL quote.");
